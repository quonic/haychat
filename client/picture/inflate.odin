package picture

// zlib data, only for the colour profile of a PNG file (#302).
//
// core:compress reads them as well, and much faster, but nearly all of it runs without bounds
// checks. The picture decoder may use it, locked in as it is. This runs in the client, next to the
// account's keys, on files that can come from anywhere. So here is a plain one, with the checks
// that Odin makes, for a few kilobytes.

import "core:hash"

@(private = "file")
Inflater :: struct {
	reader:        ^Reader,
	position, end: u64, // of the bytes not read yet
	bits:          u32, // read, but not used; the next one is the lowest
	bitCount:      uint,
	out:           ^[dynamic]u8,
	maxBytes:      int,
	window:        int, // how far back copies may reach
	error:         CleanError,
}

@(private = "file")
CODE_BITS_MAX :: 15

// How many codes there are of each length, and the symbols in the order of their codes.
@(private = "file")
Codes :: struct {
	counts:  [CODE_BITS_MAX + 1]u16,
	symbols: [288]u16,
}

// Fills out, which is empty, with what the zlib data between start and end hold, and returns where
// they end. More than maxBytes are Unsupported.
@(private)
inflateZlib :: proc(
	reader: ^Reader,
	start, end: u64,
	out: ^[dynamic]u8,
	maxBytes: int,
) -> (
	dataEnd: u64,
	error: CleanError,
) {
	z := Inflater{reader = reader, position = start, end = end, out = out, maxBytes = maxBytes}
	head, headOK := Reader_bytes(reader, start, 2)
	// Deflate, copies from at most 32 KB back or what is stated, no dictionary, and a sum that the
	// format asks for.
	if !headOK || end - start < 2 || head[0] & 0x0F != 8 || head[0] >> 4 > 7 ||
	   head[1] & 0x20 != 0 || bigU16(head) % 31 != 0 {
		return 0, .Damaged
	}
	z.position += 2
	z.window = 1 << (8 + head[0] >> 4)
	if !Inflater_blocks(&z) {
		return 0, z.error == .None ? .Damaged : z.error
	}
	checksum, checksumOK := Reader_bytes(reader, z.position, 4)
	if !checksumOK || end - z.position < 4 || bigU32(checksum) != hash.adler32(out[:]) {
		return 0, .Damaged
	}
	return z.position + 4, .None
}

// Appends data as zlib data that are not compressed: blocks with their length, and once more
// with every bit turned over.
@(private)
appendZlibStored :: proc(out: ^[dynamic]u8, data: []u8) {
	append(out, 0x78, 0x01)
	rest := data
	for {
		count := min(len(rest), 0xFFFF)
		isLast := count == len(rest)
		low, high := u8(count), u8(count >> 8)
		append(out, u8(isLast), low, high, ~low, ~high)
		append(out, ..rest[:count])
		rest = rest[count:]
		if isLast {
			break
		}
	}
	checksum: [4]u8
	putBigU32(checksum[:], hash.adler32(data))
	append(out, ..checksum[:])
}

@(private = "file")
Inflater_bits :: proc(z: ^Inflater, count: uint) -> (value: int, ok: bool) {
	for z.bitCount < count {
		if z.position >= z.end {
			return 0, false
		}
		next := Reader_bytes(z.reader, z.position, 1) or_return
		z.bits |= u32(next[0]) << z.bitCount
		z.bitCount += 8
		z.position += 1
	}
	value = int(z.bits & (u32(1) << count - 1))
	z.bits >>= count
	z.bitCount -= count
	return value, true
}

@(private = "file")
Inflater_hasRoom :: proc(z: ^Inflater, count: int) -> bool {
	if count > z.maxBytes - len(z.out) {
		z.error = .Unsupported
		return false
	}
	return true
}

@(private = "file")
Inflater_blocks :: proc(z: ^Inflater) -> bool {
	for {
		isLast := Inflater_bits(z, 1) or_return
		kind := Inflater_bits(z, 2) or_return
		switch kind {
		case 0:
			Inflater_stored(z) or_return
		case 1:
			lengths: [288 + 32]u8
			for &length, symbol in lengths {
				switch symbol {
				case 0 ..< 144:
					length = 8
				case 144 ..< 256:
					length = 9
				case 256 ..< 280:
					length = 7
				case 280 ..< 288:
					length = 8
				case:
					length = 5
				}
			}
			Inflater_compressed(z, lengths[:288], lengths[288:]) or_return
		case 2:
			Inflater_dynamic(z) or_return
		case:
			return false
		}
		if isLast == 1 {
			return true
		}
	}
}

// Bytes as they are, after the rest of the last one that was begun.
@(private = "file")
Inflater_stored :: proc(z: ^Inflater) -> bool {
	z.bits, z.bitCount = 0, 0
	head := Reader_bytes(z.reader, z.position, 4) or_return
	length := littleU16(head)
	if z.end - z.position < 4 + u64(length) || littleU16(head[2:]) != ~length {
		return false
	}
	Inflater_hasRoom(z, int(length)) or_return
	data := Reader_bytes(z.reader, z.position + 4, int(length)) or_return
	append(z.out, ..data)
	z.position += 4 + u64(length)
	return true
}

// A block that begins with the lengths of its own codes, which are compressed in turn.
@(private = "file")
Inflater_dynamic :: proc(z: ^Inflater) -> bool {
	literals := 257 + (Inflater_bits(z, 5) or_return)
	distances := 1 + (Inflater_bits(z, 5) or_return)
	given := 4 + (Inflater_bits(z, 4) or_return)
	if literals > 286 || distances > 30 {
		return false
	}
	order := [19]int{16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15}
	lengthLengths: [19]u8
	for place in order[:given] {
		lengthLengths[place] = u8(Inflater_bits(z, 3) or_return)
	}
	codes := codesFrom(lengthLengths[:]) or_return
	lengths: [286 + 30]u8
	for index := 0; index < literals + distances; {
		symbol := Inflater_symbol(z, &codes) or_return
		value, count := u8(0), 1
		switch symbol {
		case 16:
			if index == 0 {
				return false
			}
			value = lengths[index - 1]
			count = 3 + (Inflater_bits(z, 2) or_return)
		case 17:
			count = 3 + (Inflater_bits(z, 3) or_return)
		case 18:
			count = 11 + (Inflater_bits(z, 7) or_return)
		case:
			value = u8(symbol)
		}
		if count > literals + distances - index {
			return false
		}
		for &length in lengths[index:][:count] {
			length = value
		}
		index += count
	}
	return Inflater_compressed(z, lengths[:literals], lengths[literals:][:distances])
}

// Bytes, and copies of earlier ones: a length and how far back.
@(private = "file")
Inflater_compressed :: proc(z: ^Inflater, literalLengths, distanceLengths: []u8) -> bool {
	END :: 256
	lengthBases := [29]int {
		3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115,
		131, 163, 195, 227, 258,
	}
	distanceBases := [30]int {
		1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
		2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
	}
	literalCodes := codesFrom(literalLengths) or_return
	distanceCodes := codesFrom(distanceLengths) or_return
	for {
		symbol := Inflater_symbol(z, &literalCodes) or_return
		if symbol == END {
			return true
		}
		if symbol < END {
			Inflater_hasRoom(z, 1) or_return
			append(z.out, u8(symbol))
			continue
		}
		index := symbol - END - 1
		if index >= len(lengthBases) {
			return false
		}
		lengthBits := index < 8 || index == 28 ? 0 : uint(index / 4 - 1)
		length := lengthBases[index] + (Inflater_bits(z, lengthBits) or_return)
		far := Inflater_symbol(z, &distanceCodes) or_return
		if far >= len(distanceBases) {
			return false
		}
		distanceBits := far < 4 ? 0 : uint(far / 2 - 1)
		distance := distanceBases[far] + (Inflater_bits(z, distanceBits) or_return)
		// Beyond the window that the data themselves state, libpng may or may not find the bytes.
		if distance > len(z.out) || distance > z.window {
			return false
		}
		Inflater_hasRoom(z, length) or_return
		for _ in 0 ..< length {
			append(z.out, z.out[len(z.out) - distance])
		}
	}
}

// The codes that belong to these lengths: the shorter ones first, and those of one length in the
// order of their symbols. Not ok when there are more than fit, or fewer than that, but for none and
// for a single one of one bit. All of it as in zlib: a profile that other programs cannot read must
// not become one they can.
@(private = "file")
codesFrom :: proc(lengths: []u8) -> (codes: Codes, ok: bool) {
	for length in lengths {
		codes.counts[length] += 1
	}
	used := len(lengths) - int(codes.counts[0])
	left := 1
	places: [CODE_BITS_MAX + 2]int
	for length in 1 ..= CODE_BITS_MAX {
		left = 2 * left - int(codes.counts[length])
		if left < 0 {
			return {}, false
		}
		places[length + 1] = places[length] + int(codes.counts[length])
	}
	if left > 0 && !(used == int(codes.counts[1]) && used <= 1) {
		return {}, false
	}
	for length, symbol in lengths {
		if length != 0 {
			codes.symbols[places[length]] = u16(symbol)
			places[length] += 1
		}
	}
	return codes, true
}

// The next symbol. Its code comes with the highest bit first, unlike everything else.
@(private = "file")
Inflater_symbol :: proc(z: ^Inflater, codes: ^Codes) -> (symbol: int, ok: bool) {
	code, first, place := 0, 0, 0
	for length in 1 ..= CODE_BITS_MAX {
		code |= Inflater_bits(z, 1) or_return
		count := int(codes.counts[length])
		if code - first < count {
			return int(codes.symbols[place + code - first]), true
		}
		place += count
		first = (first + count) << 1
		code <<= 1
	}
	return 0, false
}
