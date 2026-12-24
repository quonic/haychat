package picture_decoder

// Makes a decoded picture smaller by averaging the area behind each new pixel, and turns it
// upright. The alpha is multiplied in while averaging, so a transparent edge gets no dark rim
// from the colour behind it.

import "../client/picture"

// Buffers for one picture size and target size; Mode.Play uses them again for every picture.
Shrinker :: struct {
	width, height: int, // of the target
	row:           [][4]u8, // one row of the picture as RGBA
	rowSums:       [][4]u32, // one row, averaged across
	sums:          [][4]u64, // the rows behind one row of the target, added up
}

// For pictures of one size, to be shrunk to width and height, which are at most the picture's own.
// False when there is no memory left; Shrinker_close frees what there was.
Shrinker_open :: proc(
	shrinker: ^Shrinker,
	pictureWidth, pictureHeight, width, height: int,
) -> (
	ok: bool,
) {
	shrinker.width = width
	shrinker.height = height
	if width == pictureWidth && height == pictureHeight {
		return true // copied as it is
	}
	shrinker.row = make([][4]u8, pictureWidth)
	shrinker.rowSums = make([][4]u32, width)
	shrinker.sums = make([][4]u64, width)
	return shrinker.row != nil && shrinker.rowSums != nil && shrinker.sums != nil
}

Shrinker_close :: proc(shrinker: ^Shrinker) {
	delete(shrinker.row)
	delete(shrinker.rowSums)
	delete(shrinker.sums)
	shrinker^ = {}
}

// Writes the picture as width * height RGBA pixels to target. All weights are whole numbers: a
// picture's pixel is width parts long and a target pixel pixels.width parts, so both rows are
// pixels.width * width parts; the same goes down. The largest sums (all white, SIDE_MAX pixels)
// fit: 255 * 255 * 16383 in 32 bits, and that times 16383 in 64.
Shrinker_shrink :: proc(shrinker: ^Shrinker, pixels: Pixels, target: [][4]u8) {
	width, height := shrinker.width, shrinker.height
	if width == pixels.width && height == pixels.height {
		for y in 0 ..< height {
			readRow(pixels, y, target[y * width:][:width])
		}
		return
	}
	targetY := 0
	rowLeft := pixels.height // parts of the target row that are not covered yet
	for y in 0 ..< pixels.height {
		readRow(pixels, y, shrinker.row)
		averageRow(shrinker.row, shrinker.rowSums)
		parts := height
		for parts > 0 {
			part := min(parts, rowLeft)
			for sum, x in shrinker.rowSums {
				weighted := [4]u64{u64(sum.r), u64(sum.g), u64(sum.b), u64(sum.a)}
				shrinker.sums[x] += weighted * u64(part)
			}
			parts -= part
			rowLeft -= part
			if rowLeft == 0 {
				area := pixels.width * pixels.height
				finishRow(shrinker.sums, area, target[targetY * width:][:width])
				targetY += 1
				rowLeft = pixels.height
			}
		}
	}
}

// Adds up the pixels behind each target pixel: the colours times their alpha, and the alpha.
@(private = "file")
averageRow :: proc(row: [][4]u8, sums: [][4]u32) {
	sum: [4]u32
	x := 0
	left := u32(len(row))
	for pixel in row {
		alpha := u32(pixel.a)
		value := [4]u32 {
			u32(pixel.r) * alpha,
			u32(pixel.g) * alpha,
			u32(pixel.b) * alpha,
			alpha,
		}
		parts := u32(len(sums))
		if parts >= left {
			sums[x] = sum + value * left
			parts -= left
			x += 1
			left = u32(len(row))
			sum = {}
		}
		sum += value * parts
		left -= parts
	}
}

@(private = "file")
finishRow :: proc(sums: [][4]u64, area: int, target: [][4]u8) {
	for &sum, x in sums {
		if sum.a == 0 {
			target[x] = {}
		} else {
			byAlpha := 1 / f64(sum.a)
			target[x] = {
				u8(f64(sum.r) * byAlpha + 0.5),
				u8(f64(sum.g) * byAlpha + 0.5),
				u8(f64(sum.b) * byAlpha + 0.5),
				u8(f64(sum.a) / f64(area) + 0.5),
			}
		}
		sum = {}
	}
}

// One row as 8-bit RGBA, whatever the decoder's own form is.
@(private = "file")
readRow :: proc(pixels: Pixels, y: int, row: [][4]u8) {
	bytesPerPixel := pixels.channels * pixels.depth / 8
	bytes := pixels.bytes[y * pixels.width * bytesPerPixel:][:pixels.width * bytesPerPixel]
	if pixels.depth == 16 {
		samples := (cast([^]u16)raw_data(bytes))[:len(bytes) / 2]
		for &pixel, x in row {
			sample := samples[x * pixels.channels:][:pixels.channels]
			wide: [4]u8
			for value, channel in sample {
				wide[channel] = u8(value >> 8)
			}
			pixel = rgbaOf(wide, pixels.channels)
		}
		return
	}
	switch {
	case pixels.cmyk:
		// Stored as Adobe's programs do, 255 for no ink, which is what everybody reads.
		for &pixel, x in row {
			ink := bytes[x * 4:][:4]
			key := u32(ink[3])
			pixel = {
				u8((u32(ink[0]) * key + 127) / 255),
				u8((u32(ink[1]) * key + 127) / 255),
				u8((u32(ink[2]) * key + 127) / 255),
				255,
			}
		}
	case pixels.channels == 4:
		copy(row, (cast([^][4]u8)raw_data(bytes))[:len(row)])
	case pixels.channels == 3:
		for &pixel, x in row {
			colour := bytes[x * 3:][:3]
			pixel = {colour[0], colour[1], colour[2], 255}
		}
	case:
		for &pixel, x in row {
			gray: [4]u8
			copy(gray[:], bytes[x * pixels.channels:][:pixels.channels])
			pixel = rgbaOf(gray, pixels.channels)
		}
	}
}

@(private = "file")
rgbaOf :: proc(samples: [4]u8, channels: int) -> [4]u8 {
	switch channels {
	case 1:
		return {samples[0], samples[0], samples[0], 255}
	case 2:
		return {samples[0], samples[0], samples[0], samples[1]}
	case 3:
		return {samples[0], samples[1], samples[2], 255}
	}
	return samples
}

// Copies stored (width * height) to upright, whose sides are swapped for orientations 5 to 8.
turnUpright :: proc(
	stored: [][4]u8,
	width, height: int,
	orientation: picture.Orientation,
	upright: [][4]u8,
) {
	for pixel, index in stored {
		x, y := index % width, index / width
		if orientation == 2 || orientation == 3 || orientation == 7 || orientation == 8 {
			x = width - 1 - x
		}
		if orientation == 3 || orientation == 4 || orientation == 6 || orientation == 7 {
			y = height - 1 - y
		}
		if picture.Orientation_swapsSides(orientation) {
			upright[x * height + y] = pixel
		} else {
			upright[y * width + x] = pixel
		}
	}
}
