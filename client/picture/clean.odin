package picture

// Leaves the details out of a photo (#287): EXIF (place, time, camera, serial numbers, maker
// notes), XMP, IPTC, comments and texts, embedded small pictures, and whatever follows the
// picture's end. Nothing is decoded and no byte of the picture itself changes.
//
// planClean does not write a file. It lists the pieces of the cleaned one: ranges of the original
// and a few short blocks of its own (CleanPlan), which CleanPlan_read then reads like a file. So
// the cleaned bytes never lie on a disk.
//
// Each format has a list of what is kept, and everything else goes, also what this code has never
// heard of. Kept are the picture data, the colour information (with the ICC profile), animation,
// transparency and the pixel density. Of EXIF only the orientation stays, in a new block, because
// phones store every photo the way the sensor sees it. A file that is not built as its format says
// is refused as a whole (CleanError): its details might be where nobody looks.

import "core:bytes"
import "core:hash"

// What was left out. The client's harness prints these names.
Detail :: enum u8 {
	Exif,
	XMP,
	IPTC, // and Photoshop's other blocks
	Comment,
	Text, // PNG text
	Time, // PNG's time of last change
	Thumbnail,
	Trailer, // bytes after the end of the picture
	Other,
}

Details :: bit_set[Detail;u16]

CleanError :: enum u8 {
	None,
	NotPicture, // none of the four formats
	Damaged, // ends early, or is not built as its format says
	Unsupported, // a rare variant this code does not know well enough
	TooLarge, // the cleaned file would be larger than maxBytes
	ReadFailed,
}

// Details are removed one by one, so a file with this many pieces is no photo.
MAX_PIECES :: 16 * 1024

// length bytes of the cleaned file from start on. They are at offset in the original or, when
// inserted, in CleanPlan.inserted.
Piece :: struct {
	start:    u64,
	length:   u64,
	offset:   u64,
	inserted: bool,
}

CleanPlan :: struct {
	format:   Format,
	size:     u64, // of the cleaned file
	removed:  Details, // empty: nothing about the photo was left out
	pieces:   [dynamic]Piece, // in order, without gaps
	inserted: [dynamic]u8,
	maxBytes: u64,
	error:    CleanError, // the first refusal of CleanPlan_keep or CleanPlan_insert
}

CleanPlan_deinit :: proc(plan: ^CleanPlan) {
	delete(plan.pieces)
	delete(plan.inserted)
	plan^ = {}
}

// How to read source without its details. A cleaned file larger than maxBytes (0: no limit) is
// refused as soon as that is known, so a huge file is not read to its end for nothing. The caller
// frees the plan, which is empty after an error.
planClean :: proc(
	source: Source,
	maxBytes: u64 = 0,
	allocator := context.allocator,
) -> (
	plan: CleanPlan,
	error: CleanError,
) {
	reader: Reader
	Reader_init(&reader, source, allocator)
	defer Reader_deinit(&reader, allocator)
	plan.pieces.allocator = allocator
	plan.inserted.allocator = allocator
	plan.maxBytes = maxBytes
	head, headOK := Reader_bytes(&reader, 0, int(min(source.size, SIGNATURE_BYTES)))
	if !headOK {
		return {}, .ReadFailed
	}
	plan.format = formatOf(head)
	switch plan.format {
	case .None:
		error = .NotPicture
	case .PNG:
		error = planPNG(&reader, &plan)
	case .JPEG:
		error = planJPEG(&reader, &plan)
	case .GIF:
		error = planGIF(&reader, &plan)
	case .WebP:
		error = planWebP(&reader, &plan)
	}
	if plan.error != .None {
		error = plan.error
	}
	if reader.failed {
		error = .ReadFailed
	}
	if error != .None {
		CleanPlan_deinit(&plan)
	}
	return
}

// Fills buffer with the cleaned file's bytes from offset on. False when it does not have that
// many, or source cannot be read.
CleanPlan_read :: proc(plan: CleanPlan, source: Source, buffer: []u8, offset: u64) -> bool {
	if offset > plan.size || u64(len(buffer)) > plan.size - offset {
		return false
	}
	// The last piece that starts at or before offset.
	low, high := 0, len(plan.pieces)
	for high - low > 1 {
		middle := (low + high) / 2
		if plan.pieces[middle].start <= offset {
			low = middle
		} else {
			high = middle
		}
	}
	rest := buffer
	position := offset
	for index := low; len(rest) > 0; index += 1 {
		piece := plan.pieces[index]
		skipped := position - piece.start
		count := int(min(u64(len(rest)), piece.length - skipped))
		from := piece.offset + skipped
		if piece.inserted {
			copy(rest[:count], plan.inserted[int(from):])
		} else if !source.readAt(source.data, rest[:count], from) {
			return false
		}
		rest = rest[count:]
		position += u64(count)
	}
	return true
}

// Whether the plan can take length more bytes. The first refusal stays in plan.error.
@(private)
CleanPlan_grow :: proc(plan: ^CleanPlan, length: u64) -> bool {
	if plan.error == .None && plan.maxBytes > 0 && length > plan.maxBytes - plan.size {
		plan.error = .TooLarge
	}
	if plan.error == .None && len(plan.pieces) >= MAX_PIECES {
		plan.error = .Unsupported
	}
	return plan.error == .None
}

// Keeps length bytes of the original from offset on.
@(private)
CleanPlan_keep :: proc(plan: ^CleanPlan, offset, length: u64) -> bool {
	if length == 0 {
		return true
	}
	CleanPlan_grow(plan, length) or_return
	if count := len(plan.pieces); count > 0 {
		last := &plan.pieces[count - 1]
		if !last.inserted && last.offset + last.length == offset {
			last.length += length
			plan.size += length
			return true
		}
	}
	append(&plan.pieces, Piece{start = plan.size, length = length, offset = offset})
	plan.size += length
	return true
}

// Puts a copy of data in the cleaned file.
@(private)
CleanPlan_insert :: proc(plan: ^CleanPlan, data: []u8) -> bool {
	CleanPlan_grow(plan, u64(len(data))) or_return
	append(
		&plan.pieces,
		Piece {
			start = plan.size,
			length = u64(len(data)),
			offset = u64(len(plan.inserted)),
			inserted = true,
		},
	)
	append(&plan.inserted, ..data)
	plan.size += u64(len(data))
	return true
}

// The picture ends at end: whatever follows goes.
@(private)
CleanPlan_end :: proc(plan: ^CleanPlan, reader: ^Reader, end: u64) {
	if end < reader.source.size {
		plan.removed += {.Trailer}
	}
}

// What to do with an EXIF block, the TIFF data of length bytes at offset.
@(private)
ExifFate :: enum u8 {
	Drop,
	Keep, // it is the one a cleaned picture has
	Replace, // with exifMinimal(orientation)
}

@(private)
exifFate :: proc(reader: ^Reader, offset, length: u64) -> (fate: ExifFate, orientation: u8) {
	orientation = exifOrientation(reader, offset, length)
	// 1 is how a picture without the entry is shown.
	if orientation <= 1 {
		return .Drop, orientation
	}
	if length == EXIF_MINIMAL_BYTES {
		minimal := exifMinimal(orientation)
		if block, ok := Reader_bytes(reader, offset, EXIF_MINIMAL_BYTES);
		   ok && bytes.equal(block, minimal[:]) {
			return .Keep, orientation
		}
	}
	return .Replace, orientation
}

// ── JPEG ─────────────────────────────────────────────────────────

// Segments: 0xFF, a code and, but for a few codes, a length that counts itself and the data. After
// a scan's header (SOS) come its data, up to the next 0xFF that neither 0x00 nor a restart follows.
@(private)
planJPEG :: proc(reader: ^Reader, plan: ^CleanPlan) -> CleanError {
	CleanPlan_keep(plan, 0, 2)
	position := u64(2)
	sawFrame, sawScan, sawExif := false, false, false
	for plan.error == .None {
		start := position
		// Any number of 0xFF may come before the code.
		code := u8(0xFF)
		for code == 0xFF {
			marker, markerOK := Reader_bytes(reader, position, 1)
			if !markerOK || (position == start && marker[0] != 0xFF) {
				return .Damaged
			}
			code = marker[0]
			position += 1
		}
		if code == 0xD9 {
			if !sawScan {
				return .Damaged
			}
			CleanPlan_keep(plan, start, position - start)
			CleanPlan_end(plan, reader, position)
			return .None
		}
		lengthBytes, lengthOK := Reader_bytes(reader, position, 2)
		if !lengthOK {
			return .Damaged
		}
		length := u64(bigU16(lengthBytes))
		if length < 2 {
			return .Damaged
		}
		// The whole segment is at hand from here on: it is smaller than the reader's window.
		segment, segmentOK := Reader_bytes(reader, position, int(length))
		if !segmentOK {
			return .Damaged
		}
		data := segment[2:]
		dataStart := position + 2
		position += length
		switch code {
		case 0xC0 ..= 0xC3, 0xC9 ..= 0xCB:
			// The frame header. A second one, or one of the kinds left out here, means a file of
			// several pictures in one, which nobody makes.
			if sawFrame {
				return .Unsupported
			}
			sawFrame = true
			CleanPlan_keep(plan, start, position - start)
		case 0xC4, 0xCC, 0xDB, 0xDC, 0xDD:
			// Tables, the number of lines, the restart interval.
			CleanPlan_keep(plan, start, position - start)
		case 0xDA:
			if !sawFrame {
				return .Damaged
			}
			sawScan = true
			CleanPlan_keep(plan, start, position - start)
			position = planJPEGScan(reader, plan, position) or_return
		case 0xE0:
			switch {
			case !hasText(data, "JFIF\x00") || len(data) < 14:
				plan.removed += {hasText(data, "JFXX\x00") ? .Thumbnail : .Other}
			case len(data) == 14:
				CleanPlan_keep(plan, start, position - start)
			case:
				header := [18]u8{0 = 0xFF, 1 = 0xE0, 3 = 16}
				// Without the last two bytes, the thumbnail's width and height.
				copy(header[4:16], data[:12])
				CleanPlan_insert(plan, header[:])
				plan.removed += {.Thumbnail}
			}
		case 0xE1:
			switch {
			case hasText(data, "Exif\x00") && len(data) > 6:
				fate, orientation := exifFate(reader, dataStart + 6, u64(len(data) - 6))
				switch {
				case sawExif || fate == .Drop:
					plan.removed += {.Exif}
				case fate == .Keep:
					sawExif = true
					CleanPlan_keep(plan, start, position - start)
				case:
					sawExif = true
					block := [10 + EXIF_MINIMAL_BYTES]u8 {
						0 = 0xFF,
						1 = 0xE1,
						3 = 8 + EXIF_MINIMAL_BYTES,
						4 = 'E',
						5 = 'x',
						6 = 'i',
						7 = 'f',
					}
					minimal := exifMinimal(orientation)
					copy(block[10:], minimal[:])
					CleanPlan_insert(plan, block[:])
					plan.removed += {.Exif}
				}
			case hasText(data, "http://ns.adobe.com/x"):
				plan.removed += {.XMP}
			case:
				plan.removed += {.Other}
			}
		case 0xE2:
			if hasText(data, "ICC_PROFILE\x00") {
				CleanPlan_keep(plan, start, position - start)
			} else {
				plan.removed += {.Other}
			}
		case 0xED:
			plan.removed += {.IPTC}
		case 0xEE:
			// Adobe's block says how the colours are stored: without it some pictures come out in
			// the wrong ones.
			switch {
			case !hasText(data, "Adobe") || len(data) < 12:
				plan.removed += {.Other}
			case len(data) == 12:
				CleanPlan_keep(plan, start, position - start)
			case:
				block := [16]u8{0 = 0xFF, 1 = 0xEE, 3 = 14}
				copy(block[4:], data[:12])
				CleanPlan_insert(plan, block[:])
				plan.removed += {.Other}
			}
		case 0xE3 ..= 0xEC, 0xEF:
			plan.removed += {.Other}
		case 0xFE:
			plan.removed += {.Comment}
		case 0x00 ..= 0x01, 0xD0 ..= 0xD8:
			// Nothing of these has a length, or a place outside a scan.
			return .Damaged
		case:
			return .Unsupported
		}
	}
	return plan.error
}

// Keeps a scan's data from start on. Returns where the next segment begins.
@(private)
planJPEGScan :: proc(
	reader: ^Reader,
	plan: ^CleanPlan,
	start: u64,
) -> (
	position: u64,
	error: CleanError,
) {
	position = start
	for plan.error == .None {
		some, ok := Reader_some(reader, position)
		if !ok {
			return position, .Damaged
		}
		count := bytes.index_byte(some, 0xFF)
		if count < 0 {
			count = len(some)
		}
		CleanPlan_keep(plan, position, u64(count))
		position += u64(count)
		if count == len(some) {
			continue
		}
		pair, pairOK := Reader_bytes(reader, position, 2)
		if !pairOK {
			return position, .Damaged
		}
		switch pair[1] {
		case 0x00, 0xD0 ..= 0xD7:
			CleanPlan_keep(plan, position, 2)
			position += 2
		case 0xFF:
			// The second one may begin the next segment.
			CleanPlan_keep(plan, position, 1)
			position += 1
		case:
			return position, .None
		}
	}
	return position, plan.error
}

// ── PNG ──────────────────────────────────────────────────────────

// Chunks: length, type, data, checksum. An upper case first letter means a reader must know the
// chunk to show the picture.
@(private)
planPNG :: proc(reader: ^Reader, plan: ^CleanPlan) -> CleanError {
	CleanPlan_keep(plan, 0, len(PNG_SIGNATURE))
	position := u64(len(PNG_SIGNATURE))
	sawData, sawExif := false, false
	for plan.error == .None {
		start := position
		head, headOK := Reader_bytes(reader, start, 8)
		if !headOK {
			return .Damaged
		}
		length := u64(bigU32(head))
		kind: [4]u8
		copy(kind[:], head[4:])
		if length > 0x7FFF_FFFF || length + 12 > reader.source.size - start {
			return .Damaged
		}
		for letter in kind {
			if (letter | 0x20) < 'a' || (letter | 0x20) > 'z' {
				return .Damaged
			}
		}
		position = start + length + 12
		if (start == len(PNG_SIGNATURE)) != (string(kind[:]) == "IHDR") {
			return .Damaged
		}
		switch string(kind[:]) {
		case "IEND":
			if !sawData || length != 0 {
				return .Damaged
			}
			CleanPlan_keep(plan, start, position - start)
			CleanPlan_end(plan, reader, position)
			return .None
		case "IDAT":
			sawData = true
			CleanPlan_keep(plan, start, position - start)
		case "IHDR", "PLTE", "tRNS", "bKGD", "hIST", "pHYs", "sBIT":
			CleanPlan_keep(plan, start, position - start)
		case "cHRM", "gAMA", "iCCP", "sRGB", "cICP", "mDCV", "mDCv", "cLLI", "cLLi":
			CleanPlan_keep(plan, start, position - start)
		case "acTL", "fcTL", "fdAT":
			CleanPlan_keep(plan, start, position - start)
		case "eXIf":
			fate, orientation := exifFate(reader, start + 8, length)
			switch {
			case sawExif || fate == .Drop:
				plan.removed += {.Exif}
			case fate == .Keep:
				sawExif = true
				CleanPlan_keep(plan, start, position - start)
			case:
				sawExif = true
				block := [12 + EXIF_MINIMAL_BYTES]u8 {
					3 = EXIF_MINIMAL_BYTES,
					4 = 'e',
					5 = 'X',
					6 = 'I',
					7 = 'f',
				}
				minimal := exifMinimal(orientation)
				copy(block[8:], minimal[:])
				checksum := hash.crc32(block[4:8 + EXIF_MINIMAL_BYTES])
				putBigU32(block[8 + EXIF_MINIMAL_BYTES:], checksum)
				CleanPlan_insert(plan, block[:])
				plan.removed += {.Exif}
			}
		case "tEXt", "zTXt", "iTXt":
			XMP_KEYWORD :: "XML:com.adobe.xmp"
			keyword, _ := Reader_bytes(reader, start + 8, int(min(length, len(XMP_KEYWORD))))
			plan.removed += {hasText(keyword, XMP_KEYWORD) ? .XMP : .Text}
		case "tIME":
			plan.removed += {.Time}
		case:
			if kind[0] & 0x20 == 0 {
				return .Unsupported
			}
			plan.removed += {.Other}
		}
	}
	return plan.error
}

// ── GIF ──────────────────────────────────────────────────────────

// A header, then blocks: pictures (0x2C), extensions (0x21, a label) and the end (0x3B). Their data
// are runs of up to 255 bytes, each after its length, closed by a length of 0. A length that leads
// past the file's end is noticed at the next read, which finds nothing there.
@(private)
planGIF :: proc(reader: ^Reader, plan: ^CleanPlan) -> CleanError {
	head, headOK := Reader_bytes(reader, 0, 13)
	if !headOK {
		return .Damaged
	}
	position := 13 + gifColorTableBytes(head[10])
	CleanPlan_keep(plan, 0, position)
	sawImage := false
	for plan.error == .None {
		start := position
		block, blockOK := Reader_bytes(reader, start, 1)
		if !blockOK {
			return .Damaged
		}
		switch block[0] {
		case 0x3B:
			if !sawImage {
				return .Damaged
			}
			CleanPlan_keep(plan, start, 1)
			CleanPlan_end(plan, reader, start + 1)
			return .None
		case 0x2C:
			descriptor, descriptorOK := Reader_bytes(reader, start, 10)
			if !descriptorOK {
				return .Damaged
			}
			// The table, then the code size of the data that follow.
			position = start + 10 + gifColorTableBytes(descriptor[9]) + 1
			sawImage = true
			CleanPlan_keep(plan, start, position - start)
			position = planGIFData(reader, plan, position, true) or_return
		case 0x21:
			label, labelOK := Reader_bytes(reader, start, 3)
			if !labelOK {
				return .Damaged
			}
			position = start + 2
			keep := false
			detail := Detail.Other
			switch label[1] {
			case 0xF9:
				// How long a picture of the animation stays, and which colour is transparent.
				if label[2] != 4 {
					return .Damaged
				}
				keep = true
			case 0xFE:
				detail = .Comment
			case 0xFF:
				name, nameOK := Reader_bytes(reader, start + 2, 12)
				if !nameOK {
					return .Damaged
				}
				if name[0] == 11 {
					switch string(name[1:]) {
					case "NETSCAPE2.0", "ANIMEXTS1.0", "ICCRGBG1012":
						// How often the animation repeats, and the colour profile.
						keep = true
					case "XMP DataXMP":
						// Not runs like the others, but a tail made for readers that take it for
						// them leads to its end.
						detail = .XMP
					case "MGKIPTC0000", "MGK8BIM0000":
						detail = .IPTC
					}
				}
			}
			if keep {
				CleanPlan_keep(plan, start, 2)
			} else {
				plan.removed += {detail}
			}
			position = planGIFData(reader, plan, position, keep) or_return
		case:
			return .Damaged
		}
	}
	return plan.error
}

@(private)
gifColorTableBytes :: proc(flags: u8) -> u64 {
	return flags & 0x80 == 0 ? 0 : 3 << (uint(flags & 7) + 1)
}

// Walks the runs from start on, and keeps them if asked to. Returns where they end.
@(private)
planGIFData :: proc(
	reader: ^Reader,
	plan: ^CleanPlan,
	start: u64,
	keep: bool,
) -> (
	position: u64,
	error: CleanError,
) {
	position = start
	for plan.error == .None {
		run, ok := Reader_bytes(reader, position, 1)
		if !ok {
			return position, .Damaged
		}
		length := u64(run[0]) + 1
		if keep {
			CleanPlan_keep(plan, position, length)
		}
		position += length
		if length == 1 {
			return position, .None
		}
	}
	return position, plan.error
}

// ── WebP ─────────────────────────────────────────────────────────

@(private)
WEBP_FLAG_EXIF :: 0x08
@(private)
WEBP_FLAG_XMP :: 0x04

// RIFF: a header with the size of the rest, then chunks: a name, a length, the data, and a zero
// byte after data of odd length. A file with more than the picture begins with VP8X, whose flags
// say what else there is.
@(private)
planWebP :: proc(reader: ^Reader, plan: ^CleanPlan) -> CleanError {
	HEADER_BYTES :: 12
	// Where VP8X's flags are in plan.inserted: after the header and the chunk's own eight bytes.
	FLAGS_INDEX :: HEADER_BYTES + 8
	header := [HEADER_BYTES]u8 {
		0  = 'R',
		1  = 'I',
		2  = 'F',
		3  = 'F',
		8  = 'W',
		9  = 'E',
		10 = 'B',
		11 = 'P',
	}
	head, headOK := Reader_bytes(reader, 0, HEADER_BYTES)
	if !headOK {
		return .Damaged
	}
	end := u64(littleU32(head[4:])) + 8
	if end > reader.source.size {
		return .Damaged
	}
	// The size and the flags are filled in at the end.
	CleanPlan_insert(plan, header[:])
	position := u64(HEADER_BYTES)
	extended, sawImage, sawFrame, sawExif := false, false, false, false
	for plan.error == .None && position < end {
		start := position
		if end - start < 8 {
			return .Damaged
		}
		chunk, chunkOK := Reader_bytes(reader, start, 8)
		if !chunkOK {
			return .Damaged
		}
		kind: [4]u8
		copy(kind[:], chunk)
		length := u64(littleU32(chunk[4:]))
		if length > end - start - 8 {
			return .Damaged
		}
		first := start == HEADER_BYTES
		position = start + 8 + length + length & 1
		keep := false
		switch string(kind[:]) {
		case "VP8X":
			if !first || length != 10 {
				return .Damaged
			}
			extended = true
			data, dataOK := Reader_bytes(reader, start, 18)
			if !dataOK {
				return .Damaged
			}
			CleanPlan_insert(plan, data)
		case "VP8 ", "VP8L":
			if sawImage || sawFrame || !(first || extended) {
				return .Damaged
			}
			sawImage = true
			keep = true
		case "ICCP", "ALPH", "ANIM":
			if !extended {
				return .Damaged
			}
			keep = true
		case "ANMF":
			if !extended || sawImage {
				return .Damaged
			}
			webpCheckFrame(reader, start + 8, length) or_return
			sawFrame = true
			keep = true
		case "EXIF":
			offset := start + 8
			// The name in front belongs to JPEG only, but some programs write it here too.
			if name, _ := Reader_bytes(reader, offset, int(min(length, 6)));
			   hasText(name, "Exif\x00\x00") {
				offset += 6
			}
			fate, orientation := exifFate(reader, offset, start + 8 + length - offset)
			switch {
			case !extended || sawExif || fate == .Drop:
				plan.removed += {.Exif}
			case fate == .Keep && offset == start + 8:
				sawExif = true
				keep = true
			case:
				sawExif = true
				block := [8 + EXIF_MINIMAL_BYTES]u8 {
					0 = 'E',
					1 = 'X',
					2 = 'I',
					3 = 'F',
					4 = EXIF_MINIMAL_BYTES,
				}
				minimal := exifMinimal(orientation)
				copy(block[8:], minimal[:])
				CleanPlan_insert(plan, block[:])
				plan.removed += {.Exif}
			}
		case "XMP ":
			plan.removed += {.XMP}
		case:
			plan.removed += {.Other}
		}
		if keep {
			if position > end {
				return .Damaged
			}
			CleanPlan_keep(plan, start, position - start)
		}
	}
	if plan.error != .None {
		return plan.error
	}
	if !sawImage && !sawFrame {
		return .Damaged
	}
	if plan.size - 8 > u64(max(u32)) {
		return .Unsupported
	}
	CleanPlan_end(plan, reader, end)
	putLittleU32(plan.inserted[4:], u32(plan.size - 8))
	if extended {
		plan.inserted[FLAGS_INDEX] &~= WEBP_FLAG_EXIF | WEBP_FLAG_XMP
		if sawExif {
			plan.inserted[FLAGS_INDEX] |= WEBP_FLAG_EXIF
		}
	}
	return .None
}

// A frame of an animation holds chunks of its own after its 16 bytes: only picture data, or the
// file is refused.
@(private)
webpCheckFrame :: proc(reader: ^Reader, start, length: u64) -> CleanError {
	position, end := start + 16, start + length
	sawImage := false
	for position < end {
		if end - position < 8 {
			return .Damaged
		}
		chunk, ok := Reader_bytes(reader, position, 8)
		if !ok {
			return .Damaged
		}
		switch string(chunk[:4]) {
		case "VP8 ", "VP8L":
			sawImage = true
		case "ALPH":
		case:
			return .Unsupported
		}
		chunkLength := u64(littleU32(chunk[4:]))
		chunkLength += chunkLength & 1
		if chunkLength > end - position - 8 {
			return .Damaged
		}
		position += 8 + chunkLength
	}
	return sawImage ? .None : .Damaged
}
