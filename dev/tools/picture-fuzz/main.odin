package picture_fuzz

// Decodes the picture decoder's test pictures with random changes, to find crashes (#142).
// check.sh runs a fixed number of cases with fixed numbers on every pull request, built with
// AddressSanitizer; dev/picture-fuzz.sh runs it for as long as asked with new ones.
//
//     picture-fuzz png|jpeg|gif|webp|header|profile FIRST COUNT [NUMBER_FILE]
//     picture-fuzz save png|jpeg|gif|webp|header|profile NUMBER PICTURE_FILE
//     picture-fuzz clean PICTURE_FILE CLEANED_FILE
//
// A number always makes the same picture. NUMBER_FILE holds the one being decoded, so after a
// crash it names the culprit: repeat it with a COUNT of 1, or save the picture. The last form
// writes a picture without its details (#287), for dev/tools/picture-profile-check.py.

import decoder "../../../picture-decoder"
import "../../../client/picture"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

@(private)
Kind :: enum {
	PNG,
	JPEG,
	GIF,
	WebP,
	Header, // only the size, of any format, before and after its details are removed
	Profile, // a changed colour profile, in a picture of any format, without its details (#302)
}

@(private, rodata)
KIND_NAMES := [Kind]string {
	.PNG     = "png",
	.JPEG    = "jpeg",
	.GIF     = "gif",
	.WebP    = "webp",
	.Header  = "header",
	.Profile = "profile",
}

@(private)
SLOW :: 2 * time.Second

@(private)
TEST_FILES := [?][]runtime.Load_Directory_File {
	#load_directory("../../../picture-decoder/testdata"),
	#load_directory("../../../client/picture/testdata"),
}

@(private)
USAGE ::
	"usage: picture-fuzz png|jpeg|gif|webp|header|profile FIRST COUNT [NUMBER_FILE]\n" +
	"       picture-fuzz save png|jpeg|gif|webp|header|profile NUMBER PICTURE_FILE\n" +
	"       picture-fuzz clean PICTURE_FILE CLEANED_FILE"

main :: proc() {
	arguments := os.args[1:]
	if len(arguments) == 3 && arguments[0] == "clean" {
		cleanFile(arguments[1], arguments[2])
		return
	}
	saves := len(arguments) == 4 && arguments[0] == "save"
	kind, first, kindOK := readCase(saves ? arguments[1:] : arguments)
	count, countOK := 1, true
	if !saves && len(arguments) >= 3 {
		count, countOK = strconv.parse_int(arguments[2], 10)
	}
	if !kindOK || !countOK || count < 1 || len(arguments) < 3 || len(arguments) > 4 {
		fmt.eprintln(USAGE)
		os.exit(2)
	}

	pictures: [dynamic][]u8
	for folder in TEST_FILES {
		for file in folder {
			format := picture.formatOf(file.data)
			if kind == .Profile {
				if strings.has_suffix(file.name, ".icc") {
					append(&pictures, file.data)
				}
			} else if format != .None &&
			   (kind == .Header || KIND_NAMES[kind] == formatName(format)) {
				append(&pictures, file.data)
			}
		}
	}
	if saves {
		file := makeCase(kind, first, pictures[:], context.allocator)
		err := os.write_entire_file(arguments[3], file)
		os.exit(err == nil ? 0 : 1)
	}
	numberFile: ^os.File
	if len(arguments) == 4 {
		err: os.Error
		numberFile, err = os.create(arguments[3])
		if err != nil {
			fmt.eprintfln("picture-fuzz: cannot write %s: %v", arguments[3], err)
			os.exit(1)
		}
	}
	webp: decoder.WebP
	if kind == .WebP && !decoder.WebP_load(&webp, "") {
		fmt.eprintln("picture-fuzz: libwebp.so.7 is missing")
		os.exit(1)
	}

	// The decoder leaves what it allocated to the end of its process. Each piece comes from
	// malloc, so that AddressSanitizer sees a step outside it.
	heap := context.allocator
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, heap)
	shown, slow := 0, 0
	started := time.tick_now()
	for number in first ..< first + count {
		file := makeCase(kind, number, pictures[:], heap)
		if numberFile != nil {
			_, _ = os.write_at(numberFile, transmute([]u8)fmt.tprintln(number), 0)
		}
		context.allocator = mem.tracking_allocator(&tracker)
		caseStarted := time.tick_now()
		if tryCase(kind, &webp, file) {
			shown += 1
		}
		if time.tick_since(caseStarted) > SLOW {
			slow += 1
			fmt.printfln("%s case %d took %v", KIND_NAMES[kind], number, time.tick_since(caseStarted))
		}
		for address in tracker.allocation_map {
			mem.free(address, heap)
		}
		mem.tracking_allocator_clear(&tracker)
		context.allocator = heap
		delete(file)
		free_all(context.temp_allocator)
	}
	fmt.printfln(
		"%s: %d cases from %d in %.1f s, %d of them showed something, %d were slow",
		KIND_NAMES[kind],
		count,
		first,
		time.duration_seconds(time.tick_since(started)),
		shown,
		slow,
	)
}

@(private)
cleanFile :: proc(from, to: string) {
	file, err := os.read_entire_file(from, context.allocator)
	if err != nil {
		fmt.eprintfln("picture-fuzz: cannot read %s: %v", from, err)
		os.exit(1)
	}
	source := picture.sourceFromBytes(&file)
	plan, planErr := picture.planClean(source)
	if planErr != .None {
		fmt.eprintfln("picture-fuzz: %s is not cleaned: %v", from, planErr)
		os.exit(1)
	}
	cleaned := make([]u8, int(plan.size))
	if !picture.CleanPlan_read(plan, source, cleaned, 0) ||
	   os.write_entire_file(to, cleaned) != nil {
		fmt.eprintfln("picture-fuzz: cannot write %s", to)
		os.exit(1)
	}
	fmt.println(plan.removed)
}

// The kind and the case's number.
@(private)
readCase :: proc(arguments: []string) -> (kind: Kind, number: int, ok: bool) {
	if len(arguments) < 2 {
		return
	}
	number = strconv.parse_int(arguments[1], 10) or_return
	for name, candidate in KIND_NAMES {
		if name == arguments[0] {
			return candidate, number, number >= 0
		}
	}
	return
}

@(private)
formatName :: proc(format: picture.Format) -> string {
	return strings.to_lower(fmt.tprint(format), context.temp_allocator)
}

@(private)
tryCase :: proc(kind: Kind, webp: ^decoder.WebP, file: []u8) -> (shown: bool) {
	if kind == .Profile {
		_, shown = withoutDetails(file)
		return shown
	}
	header, headerOK := picture.readHeader(file)
	if kind == .Header {
		expectSameWhenCleaned(file, header, headerOK)
		return headerOK
	}
	decoded := decoder.decodeFile(webp, file, 64, 64)
	if kind == .GIF {
		play(file)
	}
	return decoded.result == .Shown
}

// What Mode.Play does: the test files have at most 5 pictures, so the last ones come
// after the first of the file again.
@(private)
play :: proc(file: []u8) {
	PICTURES :: 7
	player: decoder.GIFPlayer
	defer decoder.GIFPlayer_close(&player)
	if decoder.GIFPlayer_open(&player, file, 64, 64).result != .Shown {
		return
	}
	for _ in 0 ..< PICTURES {
		delayMS, ok := decoder.GIFPlayer_next(&player)
		if !ok {
			return
		}
		frame := picture.Frame {
			delayMS = u16le(delayMS),
		}
		assert(picture.Frame_isValid(frame), "the client refuses this picture's time")
	}
}

// The sender's client removes a photo's details and the reader's shows what is left (#287), so
// both have to find the same size and turn.
@(private)
expectSameWhenCleaned :: proc(file: []u8, header: picture.Header, headerOK: bool) {
	cleaned, cleanedOK := withoutDetails(file)
	if !cleanedOK {
		return // sent as it is, or not at all
	}
	after, afterOK := picture.readHeader(cleaned)
	after.webPFirstFrame = header.webPFirstFrame // its place in the file may change
	fmt.assertf(
		afterOK == headerOK && (!headerOK || after == header),
		"%v (%v) became %v (%v) without its details",
		header,
		headerOK,
		after,
		afterOK,
	)
}

// The picture without its details. Nothing is left to remove from it: a second time gives the same.
@(private)
withoutDetails :: proc(file: []u8) -> (cleaned: []u8, ok: bool) {
	clean :: proc(file: []u8) -> (cleaned: []u8, removed: picture.Details, ok: bool) {
		file := file
		source := picture.sourceFromBytes(&file)
		plan, err := picture.planClean(source)
		if err != .None {
			return
		}
		cleaned = make([]u8, int(plan.size))
		assert(picture.CleanPlan_read(plan, source, cleaned, 0), "the cleaned picture has no end")
		return cleaned, plan.removed, true
	}
	cleaned, _, ok = clean(file)
	if ok {
		again, removed, againOK := clean(cleaned)
		fmt.assertf(
			againOK && removed == {} && slice.equal(again, cleaned),
			"cleaning a clean picture removed %v, %v, %d of %d bytes",
			removed,
			againOK,
			len(again),
			len(cleaned),
		)
	}
	return
}

// One test picture, or one profile in a picture, with one to eight changes, by the number alone.
@(private)
makeCase :: proc(
	kind: Kind,
	number: int,
	pictures: [][]u8,
	allocator: runtime.Allocator,
) -> []u8 {
	state := rand.create(u64(number))
	context.random_generator = rand.default_random_generator(&state)
	file := slice.clone(rand.choice(pictures), allocator)
	length := len(file)
	for _ in 0 ..= rand.int_max(8) {
		// Every second change is near the start, where the sizes and tables are.
		place := rand.int_max(rand.int_max(2) == 0 ? min(700, length) : length)
		switch rand.int_max(5) {
		case 0:
			file[place] ~= 1 << uint(rand.int_max(8))
		case 1:
			file[place] = u8(rand.int_max(256))
		case 2:
			file[place] = rand.int_max(2) == 0 ? 0xff : 0
		case 3:
			// Bytes from somewhere else in the file.
			count := min(rand.int_max(32), length - place)
			from := rand.int_max(length - count + 1)
			copy(file[place:][:count], file[from:][:count])
		case 4:
			if rand.int_max(6) == 0 {
				length = max(16, rand.int_max(length))
			}
		}
	}
	if length < len(file) {
		// Its own piece of memory, so that reading further is outside it.
		short := slice.clone(file[:length], allocator)
		delete(file, allocator)
		file = short
	}
	if kind == .Profile {
		profile := file
		file = pictureAround(profile, allocator)
		delete(profile, allocator)
	}
	if picture.formatOf(file) == .PNG && rand.int_max(10) != 0 {
		repairChecksums(file)
	}
	return file
}

// A picture of one of the formats with this profile, and only what else its format asks for.
@(private)
pictureAround :: proc(profile: []u8, allocator: runtime.Allocator) -> []u8 {
	add :: proc(out: ^[dynamic]u8, parts: ..string) {
		for part in parts {
			append(out, part)
		}
	}
	number :: proc(value: $T) -> string {
		value := value
		return strings.clone_from_bytes(mem.ptr_to_bytes(&value), context.temp_allocator)
	}
	out := make([dynamic]u8, allocator)
	content := string(profile)
	switch rand.int_max(4) {
	case 0:
		// Segments of any length, hardly ever a wrong one.
		partLength := max(1 + rand.int_max(4000), (len(content) + 254) / 255)
		count := (len(content) + partLength - 1) / partLength
		add(&out, "\xFF\xD8")
		for index in 0 ..< count {
			part := content[index * partLength:min((index + 1) * partLength, len(content))]
			add(&out, "\xFF\xE2", number(u16be(len(part) + 16)), "ICC_PROFILE\x00")
			add(&out, number(u8(index + 1)), number(u8(count)), part)
		}
		add(&out, "\xFF\xC0\x00\x0B\x08\x00\x01\x00\x01\x01\x01\x11\x00")
		add(&out, "\xFF\xDA\x00\x08\x01\x01\x00\x00\x3F\x00data\xFF\xD9")
	case 1:
		// As zlib data that are not compressed: main's other kinds change compressed ones.
		blocks: [dynamic]u8
		blocks.allocator = context.temp_allocator
		add(&blocks, "icc\x00\x00\x78\x01\x01", number(u16le(len(content))))
		add(&blocks, number(~u16le(len(content))), content)
		add(&blocks, number(u32be(hash.adler32(profile))))
		add(&out, "\x89PNG\r\n\x1A\n", number(u32be(13)), "IHDR")
		add(&out, number(u32be(1)), number(u32be(1)), "\x08\x00\x00\x00\x00", "none")
		add(&out, number(u32be(len(blocks))), "iCCP", string(blocks[:]), "none")
		add(&out, number(u32be(4)), "IDAT", "data", "none")
		add(&out, number(u32be(0)), "IEND", "none")
	case 2:
		add(&out, "GIF89a\x01\x00\x01\x00\x00\x00\x00", "\x21\xFF\x0BICCRGBG1012")
		runLength := 1 + rand.int_max(255)
		for rest := content; len(rest) > 0; {
			count := min(runLength, len(rest))
			add(&out, number(u8(count)), rest[:count])
			rest = rest[count:]
		}
		add(&out, "\x00", ",\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00", ";")
	case 3:
		padding := len(content) % 2 == 0 ? "" : "\x00"
		length := 4 + 18 + 8 + len(content) + len(padding) + 12
		add(&out, "RIFF", number(u32le(length)), "WEBP")
		add(&out, "VP8X", number(u32le(10)), "\x20\x00\x00\x00\x00\x00\x00\x00\x00\x00")
		add(&out, "ICCP", number(u32le(len(content))), content, padding)
		add(&out, "VP8 ", number(u32le(4)), "data")
	}
	// Its own piece of memory, without room at the end.
	shrink(&out)
	return out[:]
}

// Without this nearly every change to a PNG would end at a wrong checksum.
@(private)
repairChecksums :: proc(file: []u8) {
	for offset := 8; offset + 12 <= len(file); {
		length := int(mem.reinterpret_copy(u32be, raw_data(file[offset:])))
		if length > len(file) - offset - 12 {
			return
		}
		checksum := u32be(hash.crc32(file[offset + 4:][:4 + length]))
		copy(file[offset + 8 + length:], mem.ptr_to_bytes(&checksum))
		offset += 12 + length
	}
}
