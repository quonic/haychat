package picture_decoder

// HayChat's own GIF decoder (#142): 87a and 89a, palettes of the file and of each picture,
// interlacing, transparency and every way to clear a picture before the next one. Odin's
// core:image has none. It reads the file through picture.bytesAt and writes only inside the
// canvas; the rest is left to Odin's bounds checks and the lock-down.

import "../client/picture"
import "core:slice"

GIF_CODES_MAX :: 4096
GIF_CODE_BITS_MAX :: 12

@(private = "file")
Palette :: [256][4]u8

// What happens to a picture's rectangle before the next one is drawn.
GIFDisposal :: enum u8 {
	None       = 0,
	Keep       = 1,
	Background = 2, // cleared to transparent, as browsers do
	Previous   = 3,
}

GIF :: struct {
	file:             []u8,
	offset:           int,
	picturesOffset:   int, // where the pictures start, for GIF_rewind
	width, height:    int,
	// What is seen now, width * height.
	canvas:           [][4]u8,
	delayMS:          int, // of the picture GIF_drawPicture drew last
	palette:          Palette, // the file's own
	// From the graphic control block before a picture.
	nextDelayMS:      int,
	nextDisposal:     GIFDisposal,
	nextTransparent:  int, // the palette's transparent colour, or -1
	// The picture on the canvas, for its disposal: x, y, end x, end y.
	drawn:            [4]int,
	drawnDisposal:    GIFDisposal,
	beforeDrawn:      [][4]u8, // the canvas under a picture with GIFDisposal.Previous
}

// The header reader has checked the signature, the size and the limits.
GIF_open :: proc(gif: ^GIF, file: []u8, width, height: int) -> (ok: bool) {
	gif^ = {
		file   = file,
		width  = width,
		height = height,
	}
	screen := picture.bytesAt(file, 6, 7) or_return
	gif.offset = 13
	if screen[4] & 0x80 != 0 {
		readPalette(gif, int(screen[4] & 7), &gif.palette) or_return
	}
	gif.picturesOffset = gif.offset
	gif.canvas = make([][4]u8, width * height)
	GIF_rewind(gif)
	return gif.canvas != nil
}

GIF_close :: proc(gif: ^GIF) {
	delete(gif.canvas)
	delete(gif.beforeDrawn)
	gif^ = {}
}

// Back to the first picture, on an empty canvas.
GIF_rewind :: proc(gif: ^GIF) {
	gif.offset = gif.picturesOffset
	gif.nextTransparent = -1
	gif.nextDelayMS = 0
	gif.nextDisposal = .None
	gif.drawnDisposal = .None
	slice.zero(gif.canvas)
}

// Moves on to the next picture. False at the end of the file, or where it is cut off or
// damaged. Asking again without drawing finds the same picture.
GIF_findPicture :: proc(gif: ^GIF) -> bool {
	for {
		block, ok := picture.bytesAt(gif.file, gif.offset, 1)
		if !ok {
			return false
		}
		switch block[0] {
		case 0x2c:
			return true
		case 0x21:
			control, isControl := picture.bytesAt(gif.file, gif.offset + 1, 6)
			if isControl && control[0] == 0xf9 && control[1] == 4 {
				disposal := control[2] >> 2 & 7
				gif.nextDisposal = disposal <= 3 ? GIFDisposal(disposal) : .None
				gif.nextTransparent = control[2] & 1 != 0 ? int(control[5]) : -1
				gif.nextDelayMS = (int(control[3]) | int(control[4]) << 8) * 10
			}
			gif.offset += 2
			if !skipBlocks(gif) {
				return false
			}
		case:
			return false // 0x3b ends the file; anything else is damage
		}
	}
}

// Draws the picture GIF_findPicture found. Data that ends early or is damaged leaves the rest
// of the picture as it was, as browsers do. False when there is not even a whole description.
GIF_drawPicture :: proc(gif: ^GIF) -> (ok: bool) {
	description := picture.bytesAt(gif.file, gif.offset, 10) or_return
	x := int(description[1]) | int(description[2]) << 8
	y := int(description[3]) | int(description[4]) << 8
	width := int(description[5]) | int(description[6]) << 8
	height := int(description[7]) | int(description[8]) << 8
	flags := description[9]
	gif.offset += 10
	palette := gif.palette
	if flags & 0x80 != 0 {
		readPalette(gif, int(flags & 7), &palette) or_return
	}

	disposeDrawn(gif)
	gif.drawn = {
		min(x, gif.width),
		min(y, gif.height),
		min(x + width, gif.width),
		min(y + height, gif.height),
	}
	gif.drawnDisposal = gif.nextDisposal
	if gif.drawnDisposal == .Previous {
		if gif.beforeDrawn == nil {
			gif.beforeDrawn = make([][4]u8, len(gif.canvas))
			if gif.beforeDrawn == nil {
				return false
			}
		}
		copy(gif.beforeDrawn, gif.canvas)
	}
	target := GIFTarget {
		gif         = gif,
		x           = x,
		y           = y,
		width       = width,
		height      = height,
		seenWidth   = clamp(gif.width - x, 0, width),
		seenHeight  = clamp(gif.height - y, 0, height),
		interlaced  = flags & 0x40 != 0,
		palette     = &palette,
		transparent = gif.nextTransparent,
	}
	drawCodes(gif, &target)

	gif.delayMS = gif.nextDelayMS
	if gif.delayMS < picture.ANIMATION_MIN_DELAY_MS {
		gif.delayMS = picture.ANIMATION_DEFAULT_DELAY_MS
	}
	gif.nextTransparent = -1
	gif.nextDelayMS = 0
	gif.nextDisposal = .None
	return true
}

@(private = "file")
disposeDrawn :: proc(gif: ^GIF) {
	#partial switch gif.drawnDisposal {
	case .Background:
		for y in gif.drawn[1] ..< gif.drawn[3] {
			slice.zero(gif.canvas[y * gif.width:][gif.drawn[0]:gif.drawn[2]])
		}
	case .Previous:
		copy(gif.canvas, gif.beforeDrawn)
	}
}

// A palette of 2, 4, 8 ... 256 colours; sizeCode is 0 to 7.
@(private = "file")
readPalette :: proc(gif: ^GIF, sizeCode: int, palette: ^Palette) -> (ok: bool) {
	count := 2 << uint(sizeCode)
	colours := picture.bytesAt(gif.file, gif.offset, count * 3) or_return
	palette^ = {}
	for index in 0 ..< count {
		colour := colours[index * 3:][:3]
		palette[index] = {colour[0], colour[1], colour[2], 255}
	}
	gif.offset += count * 3
	return true
}

// Skips a chain of data blocks, each its length and as many bytes, up to the empty one.
@(private = "file")
skipBlocks :: proc(gif: ^GIF) -> bool {
	for {
		length, ok := picture.bytesAt(gif.file, gif.offset, 1)
		if !ok {
			return false
		}
		gif.offset += 1 + int(length[0])
		if length[0] == 0 {
			return true
		}
	}
}

// Where the next colour of a picture goes.
@(private = "file")
GIFTarget :: struct {
	gif:                   ^GIF,
	x, y:                  int, // the picture's place on the canvas
	width, height:         int,
	seenWidth, seenHeight: int, // how much of it is on the canvas, from its top left corner
	interlaced:            bool,
	palette:               ^Palette,
	transparent:           int,
	column, row:           int, // inside the picture
	pass:                  int, // of the four of an interlaced picture
}

// Whether nothing that follows is on the canvas.
@(private = "file")
GIFTarget_isFull :: proc(target: ^GIFTarget) -> bool {
	lastRows := !target.interlaced || target.pass == 3
	return target.seenWidth == 0 || (target.row >= target.seenHeight && lastRows)
}

// Puts a code's run of colours. What lies outside the canvas costs a step for each row and not one
// for each pixel: a file of 1.6 MB can hold a picture of 65535 x 65535 for a canvas of one pixel.
@(private = "file")
GIFTarget_putRun :: proc(target: ^GIFTarget, runs: ^GIFRuns, code: int) {
	count := int(runs.length[code])
	colours: []u8
	for done := 0; done < count && !GIFTarget_isFull(target); {
		part := min(count - done, target.width - target.column)
		if target.row < target.seenHeight && target.column < target.seenWidth {
			if colours == nil {
				colours = GIFRuns_colours(runs, code)
			}
			gif := target.gif
			start := (target.y + target.row) * gif.width + target.x + target.column
			seen := gif.canvas[start:][:min(part, target.seenWidth - target.column)]
			for &pixel, index in seen {
				colour := colours[done + index]
				if int(colour) != target.transparent {
					pixel = target.palette[colour]
				}
			}
		}
		done += part
		target.column += part
		if target.column == target.width {
			GIFTarget_nextRow(target)
		}
	}
}

@(private = "file")
GIFTarget_nextRow :: proc(target: ^GIFTarget) {
	target.column = 0
	if !target.interlaced {
		target.row += 1
		return
	}
	// Every 8th row, then the 8th rows from 4, the 4th from 2 and the 2nd from 1.
	STEPS :: [4]int{8, 8, 4, 2}
	STARTS :: [4]int{0, 4, 2, 1}
	steps, starts := STEPS, STARTS
	target.row += steps[target.pass]
	for target.row >= target.height && target.pass < 3 {
		target.pass += 1
		target.row = starts[target.pass]
	}
}

// Every code stands for a run of colours: an earlier run (prefix) and one more colour (last).
@(private = "file")
GIFRuns :: struct {
	prefix, length:       [GIF_CODES_MAX]u16,
	first, last, colours: [GIF_CODES_MAX]u8,
}

// The run's colours, valid until the next call. They are found from the last to the first.
@(private = "file")
GIFRuns_colours :: proc(runs: ^GIFRuns, code: int) -> []u8 {
	colours := runs.colours[:runs.length[code]]
	walk := code
	#reverse for &colour in colours {
		colour = runs.last[walk]
		walk = int(runs.prefix[walk])
	}
	return colours
}

// The compressed colours (LZW with codes of growing width).
@(private = "file")
drawCodes :: proc(gif: ^GIF, target: ^GIFTarget) {
	smallest, smallestOK := picture.bytesAt(gif.file, gif.offset, 1)
	if !smallestOK {
		return
	}
	gif.offset += 1
	// Whatever happens below, the next picture starts after this one's blocks.
	blocksOffset := gif.offset
	defer {
		gif.offset = blocksOffset
		_ = skipBlocks(gif)
	}
	if smallest[0] < 1 || smallest[0] > 8 {
		return
	}

	runs: GIFRuns
	clearCode := 1 << smallest[0]
	endCode := clearCode + 1
	for code in 0 ..< clearCode {
		runs.last[code] = u8(code)
		runs.first[code] = u8(code)
		runs.length[code] = 1
	}
	nextCode := endCode + 1
	codeBits := uint(smallest[0]) + 1
	previous := -1

	bits: uint // read from the file and not used yet
	bitCount: uint
	block: []u8 // what is left of the current data block
	for !GIFTarget_isFull(target) {
		for bitCount < codeBits {
			if len(block) == 0 {
				size, sizeOK := picture.bytesAt(gif.file, gif.offset, 1)
				if !sizeOK || size[0] == 0 {
					return
				}
				blockOK: bool
				block, blockOK = picture.bytesAt(gif.file, gif.offset + 1, int(size[0]))
				if !blockOK {
					// Cut off: use what there is.
					block = gif.file[gif.offset + 1:]
					if len(block) == 0 {
						return
					}
				}
				gif.offset += 1 + len(block)
			}
			bits |= uint(block[0]) << bitCount
			bitCount += 8
			block = block[1:]
		}
		code := int(bits & (1 << codeBits - 1))
		bits >>= codeBits
		bitCount -= codeBits

		if code == clearCode {
			nextCode = endCode + 1
			codeBits = uint(smallest[0]) + 1
			previous = -1
			continue
		}
		if code == endCode {
			return
		}
		// A code may be one that this very step adds: the previous run and its first colour.
		isNew := previous >= 0 && code == nextCode && nextCode < GIF_CODES_MAX
		if !isNew && (code >= nextCode || (previous < 0 && code >= clearCode)) {
			return // damaged
		}
		if previous >= 0 && nextCode < GIF_CODES_MAX {
			runs.prefix[nextCode] = u16(previous)
			runs.first[nextCode] = runs.first[previous]
			runs.last[nextCode] = runs.first[isNew ? previous : code]
			runs.length[nextCode] = runs.length[previous] + 1
			nextCode += 1
			if nextCode == 1 << codeBits && codeBits < GIF_CODE_BITS_MAX {
				codeBits += 1
			}
		}
		GIFTarget_putRun(target, &runs, code)
		previous = code
	}
}
