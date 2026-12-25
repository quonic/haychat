package vpx

// When something on a screen stops moving, libvpx must still see that its reference shows it
// somewhere else (#377, showStaleBlocks in native/haychat_video.c).

import "core:dynlib"
import "core:fmt"
import "core:log"
import "core:testing"

// In how many blocks the last picture was changed for libvpx (hcv_encoder_blocks_changed, for
// tests only).
@(private = "file")
encoderBlocksChanged :: proc(encoder: ^Encoder, loc := #caller_location) -> int {
	address, found := dynlib.symbol_address(
		defaultLibrary.symbols.__handle,
		"hcv_encoder_blocks_changed",
	)
	assert(found, "expected the wrapper to have hcv_encoder_blocks_changed", loc)
	return int((proc "c" (encoder: ^Encoder) -> i32)(address)(encoder))
}

// A page of text that scrolls by SCROLL_ROWS in each picture and then stops.
@(private = "file")
SCROLL_ROWS :: 60

@(private = "file")
ScrolledPage :: struct {
	// The largest of the last four frames that scrolled, and the worst error in them.
	scrolledBytes: int,
	scrolledError: f64,
	// The same of the frames after the page has stopped, how many of them were encoded more
	// than once, and in how many of them blocks were changed.
	stillBytes:    int,
	stillError:    f64,
	encodedAgain:  int,
	changed:       int,
}

@(private = "file")
scrollAndStop :: proc(
	width, height, fps, kbps, scrolled, still: int,
	layers := MAX_TEMPORAL_LAYERS,
	loc := #caller_location,
) -> ScrolledPage {
	result: ScrolledPage
	test := LimitTest_open(width, height, fps, kbps, layers = layers)
	defer LimitTest_close(&test)
	// Taller than the screen, which shows a part of it, and with rows that are longer.
	page := TestPicture_make(width + 48, height + scrolled * SCROLL_ROWS)
	defer delete(page.pixels)
	TestPicture_draw(&page, .Text)
	test.picture.image.planes[1] = page.image.planes[1]
	test.picture.image.planes[2] = page.image.planes[2]
	test.picture.image.strides = page.image.strides
	errorBuffer: [256]u8
	decoder, decoderErrorText := decoderCreate(0, errorBuffer[:])
	assert(decoder != nil, fmt.tprintf("expected a decoder, got %q", decoderErrorText), loc)
	defer decoderDestroy(decoder)
	for index in 0 ..< scrolled + still {
		row := SCROLL_ROWS * min(index, scrolled - 1)
		test.picture.image.planes[0] = raw_data(page.pixels[row * (width + 48):])
		LimitTest_encode(&test)
		frame := test.frame
		assert(frame.size <= MAX_FRAME_BYTES, fmt.tprintf("%d: %d bytes", index, frame.size), loc)
		decoded, decodeResult, corrupted := decoderDecode(decoder, frame.bytes[:frame.size])
		assert(
			decodeResult == .Picture && !corrupted,
			fmt.tprintf("frame %d: %v, %v", index, decodeResult, corrupted),
			loc,
		)
		if .Discardable not_in frame.flags {
			rows := pictureRowsDiffering(encoderLastPicture(test.encoder), decoded)
			assert(
				rows == 0,
				fmt.tprintf("frame %d: %d rows are not what the encoder has", index, rows),
				loc,
			)
		}
		pictureError := lumaError(test.picture.image, decoded)
		if index >= scrolled {
			result.stillBytes = max(result.stillBytes, frame.size)
			result.stillError = max(result.stillError, pictureError)
			result.encodedAgain += frame.encodes > 1 ? 1 : 0
			result.changed += encoderBlocksChanged(test.encoder) > 0 ? 1 : 0
		} else {
			if index >= scrolled - 4 {
				result.scrolledBytes = max(result.scrolledBytes, frame.size)
				result.scrolledError = max(result.scrolledError, pictureError)
			}
			assert(
				encoderBlocksChanged(test.encoder) == 0,
				fmt.tprintf("frame %d: expected no change while the page moves", index),
				loc,
			)
		}
	}
	log.infof(
		"%dx%d, %d layers, stopped at %d: %d bytes and an error of %.1f, then %d and %.1f, %d again",
		width,
		height,
		layers,
		scrolled % 4,
		result.scrolledBytes,
		result.scrolledError,
		result.stillBytes,
		result.stillError,
		result.encodedAgain,
	)
	return result
}

// A 3840x2160 page: when it stops it does not turn into a coarse keyframe.
@(test)
testPageStaysSharpWhenScrollingStops :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	page := scrollAndStop(3840, 2160, 5, 50000, 16, 5)
	assert(
		page.encodedAgain == 0 && page.stillError <= page.scrolledError * 1.1,
		fmt.tprintf(
			"error %.1f while it scrolled, then %.1f; %d frames encoded again",
			page.scrolledError,
			page.stillError,
			page.encodedAgain,
		),
	)
}

// Wherever in the layer period a page stops, the frames after that are not much larger than those
// that scrolled: 1.4 times at most, because they get finer. Without the change that is 2 to 2.5
// times, and at the third place the error grows by half.
@(test)
testStoppingAtAnyPlaceCostsLittle :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	// For each number of layers and place of the first still picture, how many get a change: the
	// frames at even places, up to the next one of the base layer. One layer always refers to the
	// picture before.
	changes := [MAX_TEMPORAL_LAYERS][]int{{0}, {1, 0}, {1, 0, 2, 1}}
	for places, index in changes {
		layers := index + 1
		for expected, place in places {
			page := scrollAndStop(1280, 720, 30, 20000, 20 + place, 9, layers)
			assert(
				page.changed == expected,
				fmt.tprintf(
					"%d layers, place %d: expected %d, got %d",
					layers,
					place,
					expected,
					page.changed,
				),
			)
			assert(
				page.stillBytes * 10 <= page.scrolledBytes * 17 &&
				page.stillError <= page.scrolledError * 1.1,
				fmt.tprintf(
					"%d layers, place %d: %d bytes and %.1f while it scrolled, then %d and %.1f",
					layers,
					place,
					page.scrolledBytes,
					page.scrolledError,
					page.stillBytes,
					page.stillError,
				),
			)
		}
	}
}

// Exactly the blocks that are as in the last picture, but not as in the base layer's, are changed,
// once for each change of the screen; never for a camera, with one layer, or on a screen that
// stands still. The caller's picture stays as it is, and so does what is around it.
@(test)
testOnlyStaleBlocksAreChanged :: proc(t: ^testing.T) {
	if !requireLibrary(t) {
		return
	}
	BLOCK :: 64
	// Space around each row and the picture, which no picture may touch.
	MARGIN :: 40
	FRAMES :: 24
	sizes := [?][2]int{{16, 16}, {17, 63}, {64, 64}, {65, 129}, {130, 70}, {426, 240}}
	for size in sizes {
		width, height := size[0], size[1]
		columns := (width + BLOCK - 1) / BLOCK
		rows := (height + BLOCK - 1) / BLOCK
		stride := width + MARGIN
		pixels := make([]u8, stride * (height + 2) * 2)
		defer delete(pixels)
		before := make([]u8, len(pixels))
		defer delete(before)
		for &pixel, index in pixels {
			pixel = u8(16 + index * 37 % 200)
		}
		luma := pixels[stride:]
		chroma := pixels[stride * (height + 2):]
		image := Image {
			planes  = {raw_data(luma), raw_data(chroma), raw_data(chroma)},
			strides = {i32(stride), i32(stride), i32(stride)},
			width   = i32(width),
			height  = i32(height),
		}
		for layers in 1 ..= MAX_TEMPORAL_LAYERS {
			for kind in Kind {
				errorBuffer: [256]u8
				encoder, errorText := encoderCreate(
					{
						kind = kind,
						width = i32(width),
						height = i32(height),
						fps = 30,
						targetKbps = 500,
						temporalLayers = i32(layers),
					},
					errorBuffer[:],
				)
				assert(encoder != nil, errorText)
				defer encoderDestroy(encoder)
				period := 1 << uint(layers - 1)
				place := 0
				// Whether the block in each corner is as the base layer's last frame shows it:
				// the first corner changes in pictures 5, 6 and 20, the last one in 11 and 18.
				stale: [2]bool
				total := 0
				for index in 0 ..< FRAMES {
					corners := [2]bool {
						index == 5 || index == 6 || index == 20,
						index == 11 || index == 18,
					}
					if corners[0] {
						luma[0] += 1
					}
					if corners[1] {
						luma[(height - 1) * stride + width - 1] += 1
					}
					oneBlock := columns * rows == 1
					if oneBlock {
						corners = corners[0] || corners[1]
					}
					// The last one comes where stale blocks would be changed. It refers to nothing.
					keyframe := index == 0 || index == 19 || index == 21
					if keyframe {
						place = 0
					}
					expected := 0
					for changedNow, corner in corners {
						if oneBlock && corner == 1 {
							break
						}
						if stale[corner] && !changedNow && !keyframe && place % 2 == 0 {
							expected += 1
						}
						stale[corner] = stale[corner] || changedNow
						if place % period == 0 {
							stale[corner] = false
						}
					}
					if kind == .Camera || layers == 1 {
						expected = 0
					}
					copy(before, pixels)
					frame: LimitFrame
					produced := encoderEncode(
						encoder,
						image,
						i64(index) * 3000,
						keyframe,
						proc "c" (userdata: rawptr, frame: ^EncodedFrame) {
							(^LimitFrame)(userdata)^ = {frame.flags, frame.temporalID}
						},
						&frame,
					)
					assert(produced == 1, encoderError(encoder))
					assert(
						(frame.temporalID == 0) == (place % period == 0),
						fmt.tprintf("frame %d is of layer %d", index, frame.temporalID),
					)
					changed := encoderBlocksChanged(encoder)
					total += changed
					assert(
						changed == expected,
						fmt.tprintf(
							"%dx%d, %v, %d layers, frame %d: expected %d blocks, got %d",
							width,
							height,
							kind,
							layers,
							index,
							expected,
							changed,
						),
					)
					assert(
						string(before) == string(pixels),
						fmt.tprintf("%dx%d, frame %d: the picture changed", width, height, index),
					)
					place += 1
				}
				assert(
					(total > 0) == (kind == .Screen && layers > 1),
					fmt.tprintf("%v, %d layers: %d blocks in all", kind, layers, total),
				)
			}
		}
	}
}

@(private = "file")
LimitFrame :: struct {
	flags:      FrameFlags,
	temporalID: i32,
}
