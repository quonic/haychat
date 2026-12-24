package picture

// A picture's colour profile without what it says about somebody's screen or camera (#302): names,
// serial numbers, dates, copyright lines, the programs that made it, and whatever else is in it
// that no colour is computed from.
//
// The profile keeps its length and every number that counts keeps its place, so colours stay
// exactly as they were. It works the way clean.odin does: what a program computes colours from is
// copied, piece by piece, into a block of zeros, so nothing else can stay behind, not in unused
// bytes either. The other tags keep their place in the profile's list, with a name that no program
// looks for and an empty text for their data: Chrome gives up on a profile in which a tag it knows
// has data of another kind. The description and the copyright line, which every profile must have,
// keep their names.
//   - A tag this code has never heard of is one of the others. The ICC has programs convert colours
//     without tags they do not know, and nearly every screen's profile has some of its maker's:
//     refusing those would only have people send the picture as it is.
//   - A tag that colours are computed from, in a form this code cannot follow, is refused with the
//     whole file: to keep it could keep a name, to replace it would change the colours.
//   - Numbers that no program needs for a picture's colours go like the names: how the screen was
//     looked at and measured (view, meas, lumi), its black (bkpt), what a printer cannot print
//     (gamt) and previews (pre0 to pre2). LittleCMS, skcms (Chrome) and the ICC's own description
//     of the conversion compute nothing from them. ArgyllCMS does from its own arts, so that stays.
//   - Even a standard profile such as sRGB is treated like this. A list of the well-known ones
//     would save next to nothing, and it could never be complete: many programs write their own
//     sRGB, with the time they did it.
// The numbers themselves can still be told apart: pictures with the profile of the same calibrated
// screen have the same ones. And since everything keeps its place, one can see which tags there
// were, in which order, and how long the texts in them.

import "core:hash"
import "core:math/bits"
import "core:slice"

// The largest profiles, of printers, have about 4 MB. libpng stops at 8 MB as well.
@(private)
PROFILE_BYTES_MAX :: 8 << 20
// lcms, which most programs read profiles with, takes no more.
@(private)
PROFILE_TAGS_MAX :: 100
@(private)
PROFILE_HEADER_BYTES :: 128
@(private)
PROFILE_TAG_BYTES :: 12 // of the list after the header, which begins with their number

// What a cleaned profile is called, in its description and in a PNG file.
@(private)
PROFILE_NAME :: "icc"

// A stretch of a changed profile that stayed the same is read from the original when it is at
// least this long: a shorter one is not worth a piece of the plan.
@(private)
PROFILE_SAME_MIN :: 64

@(private)
Profile :: struct {
	found:    bool, // the file has one, so a second one is refused
	original: [dynamic]u8, // as in the file, put together and uncompressed
	cleaned:  []u8, // owned, as long as original
	changed:  bool,
}

@(private)
Profile_init :: proc(profile: ^Profile, allocator := context.allocator) {
	profile.original.allocator = allocator
}

@(private)
Profile_deinit :: proc(profile: ^Profile) {
	delete(profile.cleaned, profile.original.allocator)
	delete(profile.original)
	profile^ = {}
}

// Begins the file's profile. No program makes a file with two, and which one counts would depend
// on the reader.
@(private)
Profile_begin :: proc(profile: ^Profile) -> CleanError {
	if profile.found {
		return .Unsupported
	}
	profile.found = true
	return .None
}

// Appends length bytes of the file. They are read before memory is made for them.
@(private)
Profile_add :: proc(profile: ^Profile, reader: ^Reader, offset, length: u64) -> CleanError {
	if length > u64(PROFILE_BYTES_MAX - len(profile.original)) {
		return .Unsupported
	}
	position, end := offset, offset + length
	for position < end {
		some, ok := Reader_some(reader, position)
		if !ok {
			return .Damaged
		}
		count := int(min(u64(len(some)), end - position))
		append(&profile.original, ..some[:count])
		position += u64(count)
	}
	return .None
}

// Fills cleaned once original is complete.
@(private)
Profile_clean :: proc(profile: ^Profile) -> CleanError {
	original := profile.original[:]
	profile.cleaned = make([]u8, len(original), profile.original.allocator)
	cleanProfile(original, profile.cleaned) or_return
	profile.changed = string(original) != string(profile.cleaned)
	return .None
}

// Puts length bytes of the cleaned profile, from start on, into the plan. In the file they are at
// offset, one after the other. What did not change is read from there.
@(private)
planProfile :: proc(plan: ^CleanPlan, profile: Profile, offset: u64, start, length: int) {
	original := profile.original[start:][:length]
	cleaned := profile.cleaned[start:][:length]
	at := 0
	for at < length && plan.error == .None {
		same := at
		for same < length && original[same] == cleaned[same] {
			same += 1
		}
		CleanPlan_keep(plan, offset + u64(at), u64(same - at))
		// New bytes, up to where enough of the old ones follow.
		end := same
		for index := same; index < length && index - end < PROFILE_SAME_MIN; index += 1 {
			if original[index] != cleaned[index] {
				end = index + 1
			}
		}
		CleanPlan_insert(plan, cleaned[same:end])
		if end > same {
			plan.removed += {.Profile}
		}
		at = end
	}
}

// ── In the four formats ──────────────────────────────────────────

@(private)
JPEG_PROFILE_NAME :: "ICC_PROFILE\x00"
// The name, the segment's number and how many there are.
@(private)
JPEG_PROFILE_HEAD_BYTES :: len(JPEG_PROFILE_NAME) + 2

// Where each segment's part of the profile begins, by the segment's number less one, and where the
// last one ends.
@(private)
JPEGProfileParts :: [256]int

// A profile that does not fit one segment is split over several, which carry their numbers and
// need not be in order or next to each other. Reads all of them; the first one is at start.
// Programs that find a number missing or twice show the picture without the profile, so that is
// refused: putting the profile in order would change the colours.
@(private)
jpegReadProfile :: proc(
	reader: ^Reader,
	start: u64,
	profile: ^Profile,
) -> (
	parts: JPEGProfileParts,
	error: CleanError,
) {
	Segment :: struct {
		offset, length: u64,
		found:          bool,
	}
	Profile_begin(profile) or_return
	segments: [255]Segment
	count, found := 0, 0
	position := start
	walk: for {
		segment, ok := jpegSegmentAt(reader, position)
		if !ok {
			return {}, .Damaged
		}
		position = segment.end
		switch segment.code {
		case JPEG_CODE_SCAN, JPEG_CODE_END:
			break walk
		case JPEG_CODE_APP2:
			if !hasText(segment.data, JPEG_PROFILE_NAME) {
				continue
			}
			if len(segment.data) < JPEG_PROFILE_HEAD_BYTES {
				return {}, .Damaged
			}
			number := int(segment.data[JPEG_PROFILE_HEAD_BYTES - 2])
			total := int(segment.data[JPEG_PROFILE_HEAD_BYTES - 1])
			if count == 0 {
				count = total
			}
			if total != count || number < 1 || number > count || segments[number - 1].found {
				return {}, .Damaged
			}
			segments[number - 1] = {
				offset = segment.dataStart + u64(JPEG_PROFILE_HEAD_BYTES),
				length = u64(len(segment.data) - JPEG_PROFILE_HEAD_BYTES),
				found  = true,
			}
			found += 1
		}
	}
	if found != count {
		return {}, .Damaged
	}
	for segment, index in segments[:count] {
		parts[index] = len(profile.original)
		Profile_add(profile, reader, segment.offset, segment.length) or_return
	}
	parts[count] = len(profile.original)
	return parts, Profile_clean(profile)
}

// iCCP: a name for people, a zero byte, how the profile is compressed (always 0, zlib), the
// profile. A changed one gets a new chunk, in which it is not compressed: that costs a few
// kilobytes and spares the client a compressor.
@(private)
planPNGProfile :: proc(
	reader: ^Reader,
	plan: ^CleanPlan,
	chunk: PNGChunk,
	profile: ^Profile,
) -> CleanError {
	NAME_BYTES_MAX :: 79
	Profile_begin(profile) or_return
	// Programs leave out a chunk with a wrong checksum. The new one would have a right one.
	pngChecksumIsRight(reader, chunk) or_return
	head, headOK := Reader_bytes(
		reader,
		chunk.dataStart,
		int(min(chunk.length, NAME_BYTES_MAX + 2)),
	)
	if !headOK {
		return .Damaged
	}
	nameLength := 0
	for nameLength < len(head) && head[nameLength] != 0 {
		nameLength += 1
	}
	if nameLength < 1 || nameLength > len(head) - 2 || head[nameLength + 1] != 0 {
		return .Damaged
	}
	isNamed := string(head[:nameLength]) != PROFILE_NAME
	start := chunk.dataStart + u64(nameLength) + 2
	end := chunk.dataStart + chunk.length
	if end - start > PROFILE_BYTES_MAX {
		return .Unsupported
	}
	compressedEnd := inflateZlib(reader, start, end, &profile.original, PROFILE_BYTES_MAX) or_return
	Profile_clean(profile) or_return
	if !profile.changed && !isNamed && compressedEnd == end {
		CleanPlan_keep(plan, chunk.start, chunk.end - chunk.start)
		return .None
	}
	block := make([dynamic]u8, 0, len(profile.cleaned) + 128, profile.original.allocator)
	defer delete(block)
	append(&block, "\x00\x00\x00\x00iCCP" + PROFILE_NAME + "\x00\x00")
	appendZlibStored(&block, profile.cleaned)
	putBigU32(block[:], u32(len(block) - 8))
	checksum: [4]u8
	putBigU32(checksum[:], hash.crc32(block[4:]))
	append(&block, ..checksum[:])
	CleanPlan_insert(plan, block[:])
	plan.removed += {.Profile}
	return .None
}

@(private)
pngChecksumIsRight :: proc(reader: ^Reader, chunk: PNGChunk) -> CleanError {
	checksum := u32(0)
	position, end := chunk.start + 4, chunk.dataStart + chunk.length
	if end - position > PROFILE_BYTES_MAX {
		return .Unsupported
	}
	for position < end {
		some, ok := Reader_some(reader, position)
		if !ok {
			return .Damaged
		}
		count := int(min(u64(len(some)), end - position))
		checksum = hash.crc32(some[:count], checksum)
		position += u64(count)
	}
	stored, ok := Reader_bytes(reader, end, 4)
	return ok && bigU32(stored) == checksum ? .None : .Damaged
}

// ICCRGBG1012: the profile is in the runs from start on.
@(private)
planGIFProfile :: proc(
	reader: ^Reader,
	plan: ^CleanPlan,
	start: u64,
	profile: ^Profile,
) -> (
	position: u64,
	error: CleanError,
) {
	Profile_begin(profile) or_return
	position = start
	for {
		run, ok := Reader_bytes(reader, position, 1)
		if !ok {
			return position, .Damaged
		}
		length := u64(run[0])
		Profile_add(profile, reader, position + 1, length) or_return
		position += length + 1
		if length == 0 {
			break
		}
	}
	Profile_clean(profile) or_return
	end := position
	position = start
	for at := 0; at < len(profile.cleaned) && plan.error == .None; {
		run, ok := Reader_bytes(reader, position, 1)
		if !ok {
			return position, .Damaged
		}
		length := int(run[0])
		// Another program may have written to the file since the profile was read from it.
		if length < 1 || length > len(profile.cleaned) - at {
			return position, .Damaged
		}
		CleanPlan_keep(plan, position, 1)
		planProfile(plan, profile^, position + 1, at, length)
		at += length
		position += u64(length) + 1
	}
	CleanPlan_keep(plan, position, 1)
	return end, plan.error
}

// ── The profile itself ───────────────────────────────────────────

// Copies length bytes from start on, or returns false when from does not have them. All that a
// cleaned profile has comes through here or is a constant.
@(private)
copyPart :: proc(from, to: []u8, start, length: int) -> bool {
	if start < 0 || length < 0 || start > len(from) || length > len(from) - start {
		return false
	}
	copy(to[start:][:length], from[start:][:length])
	return true
}

@(private)
ProfileTag :: struct {
	name:       [4]u8,
	start, end: int,
	kind:       ProfileTagKind,
}

@(private)
ProfileTagKind :: enum u8 {
	Other,
	Missing, // it has no data, or states a place that the profile does not have
	Color, // colours are computed from it
	Description,
	Copyright,
}

// Writes the profile without details to cleaned, which is as long and all zeros.
//
// A header of 128 bytes, the list of the tags (a name, a place, a length) and their data, which
// begin with four letters for their type and four zero bytes. Several tags may share their data.
@(private)
cleanProfile :: proc(original, cleaned: []u8) -> CleanError {
	LIST_START :: PROFILE_HEADER_BYTES + 4
	if len(original) < LIST_START || string(original[36:40]) != "acsp" {
		return .Damaged
	}
	stated := bigU32(original)
	if stated < LIST_START {
		return .Damaged
	}
	// LittleCMS goes by the shorter one when a profile states more bytes than it has. Others leave
	// such a profile out. Both have to see that it still does, but not by how many.
	size := u32(min(u64(stated), u64(len(original))))
	from, to := original[:int(size)], cleaned[:int(size)]
	cleanHeader(from, to) or_return
	putBigU32(to, stated > size ? size + 4 : size)

	tagBuffer: [PROFILE_TAGS_MAX]ProfileTag
	count := bigU32(from[PROFILE_HEADER_BYTES:])
	if count > PROFILE_TAGS_MAX {
		return .Unsupported
	}
	listEnd := LIST_START + int(count) * PROFILE_TAG_BYTES
	if !copyPart(from, to, PROFILE_HEADER_BYTES, listEnd - PROFILE_HEADER_BYTES) {
		return .Damaged
	}
	tags := tagBuffer[:int(count)]
	for &tag, index in tags {
		entry := from[LIST_START + index * PROFILE_TAG_BYTES:][:PROFILE_TAG_BYTES]
		newEntry := to[LIST_START + index * PROFILE_TAG_BYTES:][:PROFILE_TAG_BYTES]
		copy(tag.name[:], entry)
		// lcms refuses such a profile, and would take it once one of the two has another name.
		for other in tags[:index] {
			if other.name == tag.name {
				return .Damaged
			}
		}
		switch string(tag.name[:]) {
		case "rXYZ", "gXYZ", "bXYZ", "wtpt", "chad", "arts", "cicp", "rTRC", "gTRC", "bTRC",
		     "kTRC", "A2B0", "A2B1", "A2B2", "B2A0", "B2A1", "B2A2", "HAGC":
			tag.kind = .Color
		case "desc":
			tag.kind = .Description
		case "cprt":
			tag.kind = .Copyright
		case "D2B0", "D2B1", "D2B2", "D2B3", "B2D0", "B2D1", "B2D2", "B2D3":
			// Colours computed by little programs, which pictures do not come with.
			return .Unsupported
		case:
			newName := [4]u8{'n', 'o', '0' + u8(index / 10), '0' + u8(index % 10)}
			copy(newEntry, newName[:])
		}
		start, length := bigU32(entry[4:]), bigU32(entry[8:])
		switch {
		case length == 0:
			// lcms passes over it, and over one past the end. Others leave the profile out, or read
			// nothing. Each will do the same again, whatever the numbers were.
			tag.kind = .Missing
			putBigU32(newEntry[4:], 0)
		case u64(start) + u64(length) > u64(size):
			tag.kind = .Missing
			putBigU32(newEntry[4:], size)
			putBigU32(newEntry[8:], 4)
		case start < u32(listEnd):
			return .Damaged
		case:
			tag.start, tag.end = int(start), int(start) + int(length)
		}
	}

	// Tags may share data, and in some very small profiles the end of the description lies under
	// the tags that follow it. So the numbers come last, and nothing else stays in their place.
	isVersion4 := from[8] == 4
	for tag in tags {
		data := to[tag.start:tag.end]
		switch tag.kind {
		case .Color, .Missing:
		case .Description:
			writeText(data, isVersion4 ? .Translated : .Description, PROFILE_NAME)
		case .Copyright:
			writeText(data, isVersion4 ? .Translated : .Plain, PROFILE_NAME)
		case .Other:
			writeText(data, .Plain, "")
		}
	}
	for tag in tags {
		if tag.kind == .Color {
			slice.zero(to[tag.start:tag.end])
		}
	}
	for &tag in tags {
		if tag.kind == .Color {
			name := string(tag.name[:])
			copyNumbers(name, from[tag.start:tag.end], to[tag.start:tag.end]) or_return
		}
	}
	return .None
}

// The profile's header without its length: its version, what kind of device it is for, the two
// colour spaces, the signature, and the way of converting that it is made for. Zeros, which mean
// "not stated", are left for the programs and the system it was made with and for, the device's
// maker, model and properties, the flags, and the checksum.
@(private)
cleanHeader :: proc(from, to: []u8) -> CleanError {
	// Version 5 computes colours from other tags.
	if from[8] > 4 {
		return .Unsupported
	}
	copyPart(from, to, 8, 2)
	copyPart(from, to, 36, 4)
	// Only the kinds and spaces that a picture's own colours can be in, so that no other letters
	// stay either.
	switch string(from[12:16]) {
	case "mntr", "scnr", "prtr", "spac":
	case:
		return .Unsupported
	}
	switch string(from[16:20]) {
	case "RGB ", "GRAY", "CMYK", "Lab ":
	case:
		return .Unsupported
	}
	switch string(from[20:24]) {
	case "XYZ ", "Lab ":
	case:
		return .Unsupported
	}
	copyPart(from, to, 12, 12)
	// A date must be there. This is the same one for everybody, the first of June 2000.
	copy(to[24:36], []u8{2000 >> 8, 2000 & 0xFF, 0, 6, 0, 1})
	// There are four ways. libpng leaves a profile out that states a much larger number.
	way := bigU32(from[64:])
	if way > 3 {
		return .Damaged
	}
	putBigU32(to[64:], way)
	// The light that colours are described in is always the same, D50. Some programs rounded it in
	// their own way, which would tell them. LittleCMS and skcms do not look at it, and what
	// ArgyllCMS computes differs by less than a tenth of one of 255 steps. Farther from D50,
	// another light is meant.
	D50 :: [3]u32{0xF6D6, 0x10000, 0xD32D}
	NEAR :: 0x100 // 0.004
	for value, index in D50 {
		stated := bigU32(from[68 + 4 * index:])
		if stated < value - NEAR || stated > value + NEAR {
			return .Unsupported
		}
		putBigU32(to[68 + 4 * index:], value)
	}
	return .None
}

@(private)
ProfileTextType :: enum u8 {
	Plain,
	Description, // of version 2
	Translated,
}

// Fills a tag's data with a text, or with as much of it as there is room for. That depends on
// nothing in the profile but the tag's length, so a second time changes nothing, also where tags
// lie in one another.
@(private)
writeText :: proc(data: []u8, type: ProfileTextType, text: string) {
	TRANSLATION_START :: 28
	text := text
	for len(text) > 0 {
		needed := 0
		switch type {
		case .Plain:
			needed = 8 + len(text) + 1
		case .Description:
			// After the text there is room for the same in two other alphabets.
			needed = 12 + len(text) + 1 + 78
		case .Translated:
			needed = TRANSLATION_START + 2 * len(text)
		}
		if needed <= len(data) {
			break
		}
		text = text[:len(text) - 1]
	}
	block: [64]u8
	switch type {
	case .Plain:
		copy(block[:], "text")
		copy(block[8:], text)
	case .Description:
		// The length, with a zero byte.
		copy(block[:], "desc")
		block[11] = u8(len(text) + 1)
		copy(block[12:], text)
	case .Translated:
		// One translation: its language, length and place, and the text in UTF-16. Nobody has
		// tried in every program what none at all does, so that is only for a tag that is too
		// short for one, and so had none itself.
		copy(block[:], "mluc")
		block[15] = 12
		if len(data) >= TRANSLATION_START {
			block[11] = 1
			copy(block[16:], "enUS")
			block[23], block[27] = u8(2 * len(text)), TRANSLATION_START
			for index in 0 ..< len(text) {
				block[TRANSLATION_START + 1 + 2 * index] = text[index]
			}
		}
	}
	slice.zero(data)
	copy(data, block[:])
}

// Whether the ICC allows data of this type under this name (ICC.1:2022, section 9.2; for HAGC skcms
// says it, for arts ArgyllCMS). Programs read a tag with another one not at all or each in its own
// way, and the numbers of one type can hide a text under the name of another.
@(private)
tagMayHaveType :: proc(name, type: string) -> bool {
	switch name {
	case "rXYZ", "gXYZ", "bXYZ", "wtpt":
		return type == "XYZ "
	case "chad", "arts":
		return type == "sf32"
	case "cicp":
		return type == "cicp"
	case "rTRC", "gTRC", "bTRC", "kTRC":
		return type == "curv" || type == "para"
	case "A2B0", "A2B1", "A2B2":
		return type == "mft1" || type == "mft2" || type == "mAB "
	case "B2A0", "B2A1", "B2A2":
		return type == "mft1" || type == "mft2" || type == "mBA "
	case "HAGC":
		return type == "hagc"
	}
	return false
}

// Copies the numbers of a tag that colours are computed from, by its type.
@(private)
copyNumbers :: proc(name: string, from, to: []u8) -> CleanError {
	if len(from) < 8 {
		return .Damaged
	}
	type := string(from[:4])
	if !tagMayHaveType(name, type) {
		return .Unsupported
	}
	copyPart(from, to, 0, 4)
	ok := false
	switch type {
	case "XYZ ":
		ok = copyPart(from, to, 8, 12)
	case "sf32":
		ok = copyPart(from, to, 8, 36)
	case "cicp":
		ok = copyPart(from, to, 8, 4)
	case "hagc":
		ok = copyGainCurves(from, to)
	case "curv", "para":
		_, ok = copyCurve(from, to)
	case "mft1", "mft2":
		ok = copyTable(from, to)
	case "mAB ", "mBA ":
		ok = copyStages(from, to)
	}
	return ok ? .None : .Damaged
}

// A curve, as points or as a formula. Returns its length.
@(private)
copyCurve :: proc(from, to: []u8) -> (length: int, ok: bool) {
	copyPart(from, to, 0, 4) or_return
	switch string(from[:4]) {
	case "curv":
		copyPart(from, to, 8, 4) or_return
		points := int(bigU32(from[8:]))
		copyPart(from, to, 12, 2 * points) or_return
		return 12 + 2 * points, true
	case "para":
		copyPart(from, to, 8, 2) or_return
		formulaNumbers := [5]int{1, 3, 4, 5, 7}
		formula := int(bigU16(from[8:]))
		if formula >= len(formulaNumbers) {
			return 0, false
		}
		copyPart(from, to, 12, 4 * formulaNumbers[formula]) or_return
		return 12 + 4 * formulaNumbers[formula], true
	}
	return 0, false
}

// Curves one after the other, each padded to four bytes.
@(private)
copyCurves :: proc(from, to: []u8, start, count: int) -> bool {
	position := start
	for _ in 0 ..< count {
		if position > len(from) {
			return false
		}
		length := copyCurve(from[position:], to[position:]) or_return
		position += (length + 3) &~ 3
	}
	return true
}

// How many numbers a table has: outputs for each point of a grid with the given sides. Not ok when
// there are more than limit, long before the product gets too large for an int.
@(private)
tableNumbers :: proc(sides: []u8, outputs, limit: int) -> (count: int, ok: bool) {
	count = outputs
	for side in sides {
		count *= int(side)
		if count > limit {
			return 0, false
		}
	}
	return count, true
}

// The older kind of table (mft1 and mft2): a matrix, a curve for each input, the table, and a
// curve for each output, all of 8 or all of 16 bits.
@(private)
copyTable :: proc(from, to: []u8) -> bool {
	copyPart(from, to, 8, 3) or_return
	copyPart(from, to, 12, 36) or_return
	inputs, outputs := int(from[8]), int(from[9])
	if inputs < 1 || inputs > 15 || outputs < 1 || outputs > 15 {
		return false
	}
	start, width := 48, 1
	inputPoints, outputPoints := 256, 256
	if string(from[:4]) == "mft2" {
		copyPart(from, to, 48, 4) or_return
		start, width = 52, 2
		inputPoints, outputPoints = int(bigU16(from[48:])), int(bigU16(from[50:]))
	}
	sides: [15]u8
	for &side in sides {
		side = from[10]
	}
	table := tableNumbers(sides[:inputs], outputs, len(from)) or_return
	return copyPart(
		from,
		to,
		start,
		width * (inputs * inputPoints + table + outputs * outputPoints),
	)
}

// The newer kind (mAB and mBA): up to five stages, each at a place of its own or left out.
@(private)
copyStages :: proc(from, to: []u8) -> bool {
	copyPart(from, to, 8, 2) or_return
	copyPart(from, to, 12, 20) or_return
	inputs, outputs := int(from[8]), int(from[9])
	if inputs < 1 || inputs > 15 || outputs < 1 || outputs > 15 {
		return false
	}
	// The curves next to the device's colours, and the others.
	deviceCurves, otherCurves := inputs, outputs
	if string(from[:4]) == "mBA " {
		deviceCurves, otherCurves = outputs, inputs
	}
	for index in 0 ..< 5 {
		stated := bigU32(from[12 + 4 * index:])
		if stated == 0 {
			continue
		}
		if stated < 32 || u64(stated) > u64(len(from)) {
			return false
		}
		start := int(stated)
		switch index {
		case 0, 2:
			copyCurves(from, to, start, otherCurves) or_return
		case 1:
			copyPart(from, to, start, 48) or_return
		case 3:
			// The grid's sides, and how many bytes a number has.
			copyPart(from, to, start, inputs) or_return
			copyPart(from, to, start + 16, 1) or_return
			width := int(from[start + 16])
			if width != 1 && width != 2 {
				return false
			}
			table := tableNumbers(from[start:][:inputs], outputs, len(from)) or_return
			copyPart(from, to, start + 20, width * table) or_return
		case 4:
			copyCurves(from, to, start, deviceCurves) or_return
		}
	}
	return true
}

// How the bright parts of a picture are shown on screens that can show less, or more (HAGC): a
// length, and what SMPTE ST 2094-50 describes in its annex C.2. The layout is taken from Chrome's
// reader, src/codec/SkHdrAgtmParse.cpp in Skia: bytes with flags, whose unused bits are zeros, and
// numbers of 16 bits. It cannot read a later version, and nor can this.
@(private)
copyGainCurves :: proc(from, to: []u8) -> bool {
	Numbers :: struct {
		from, to: []u8,
		position: int,
	}
	// A byte of flags, of which these bits must be zeros.
	flags :: proc(numbers: ^Numbers, unused: u8) -> (value: u8, ok: bool) {
		copyPart(numbers.from, numbers.to, numbers.position, 1) or_return
		value = numbers.from[numbers.position]
		numbers.position += 1
		return value, value & unused == 0
	}
	some :: proc(numbers: ^Numbers, count: int) -> bool {
		copyPart(numbers.from, numbers.to, numbers.position, 2 * count) or_return
		numbers.position += 2 * count
		return true
	}
	if len(from) < 12 || u64(bigU32(from[8:])) > u64(len(from) - 12) {
		return false
	}
	end := 12 + int(bigU32(from[8:]))
	numbers := Numbers{from[:end], to[:end], 12}
	// Which version wrote it, and which one a reader has to know at least: 0.
	_ = flags(&numbers, 0b000_111_11) or_return
	parts := flags(&numbers, 0b00_111111) or_return
	if parts & 0x80 != 0 {
		some(&numbers, 1) or_return // how bright white is
	}
	if parts & 0x40 != 0 {
		some(&numbers, 1) or_return // how much brighter the picture gets
		curves := flags(&numbers, 0) or_return
		if curves & 0x80 != 0 {
			// The usual curves, without numbers of their own.
			if curves & 0x7F != 0 {
				return false
			}
		} else {
			count := int(curves >> 4)
			if count > 4 {
				return false
			}
			if curves >> 2 & 3 == 3 {
				some(&numbers, 8) or_return // the colours that the curves are for
			}
			mixIsShared, pointsAreShared := curves & 2 != 0, curves & 1 != 0
			points, hasSlopes := 0, false
			for index in 0 ..< count {
				some(&numbers, 1) or_return // for a screen that gets this much brighter
				if index == 0 || !mixIsShared {
					mix := flags(&numbers, 0) or_return
					if mix >> 6 == 3 {
						some(&numbers, bits.count_ones(int(mix & 0x3F))) or_return
					} else if mix & 0x3F != 0 {
						return false
					}
				}
				if index == 0 || !pointsAreShared {
					curve := flags(&numbers, 0b11) or_return
					points, hasSlopes = int(curve >> 3) + 1, curve & 4 == 0
					some(&numbers, points) or_return
				}
				some(&numbers, hasSlopes ? 2 * points : points) or_return
			}
		}
	}
	putBigU32(to[8:], u32(end - 12))
	return true
}
