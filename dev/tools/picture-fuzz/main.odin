package picture_fuzz

// Decodes the picture decoder's test pictures with random changes, to find crashes (#142).
// check.sh runs a fixed number of cases with fixed numbers on every pull request, built with
// AddressSanitizer; dev/picture-fuzz.sh runs it for as long as asked with new ones.
//
//     picture-fuzz png|jpeg|gif|webp|header FIRST COUNT [NUMBER_FILE]
//     picture-fuzz save png|jpeg|gif|webp|header NUMBER PICTURE_FILE
//
// A number always makes the same picture. NUMBER_FILE holds the one being decoded, so after a
// crash it names the culprit: repeat it with a COUNT of 1, or save the picture.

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
	Header, // only the size, of any format
}

@(private, rodata)
KIND_NAMES := [Kind]string {
	.PNG    = "png",
	.JPEG   = "jpeg",
	.GIF    = "gif",
	.WebP   = "webp",
	.Header = "header",
}

@(private)
SLOW :: 2 * time.Second

@(private)
TEST_FILES := #load_directory("../../../picture-decoder/testdata")

@(private)
USAGE ::
	"usage: picture-fuzz png|jpeg|gif|webp|header FIRST COUNT [NUMBER_FILE]\n" +
	"       picture-fuzz save png|jpeg|gif|webp|header NUMBER PICTURE_FILE"

main :: proc() {
	arguments := os.args[1:]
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
	for file in TEST_FILES {
		format := picture.formatOf(file.data)
		if format != .Unknown && (kind == .Header || KIND_NAMES[kind] == formatName(format)) {
			append(&pictures, file.data)
		}
	}
	if saves {
		err := os.write_entire_file(arguments[3], makeCase(first, pictures[:], context.allocator))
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
		file := makeCase(number, pictures[:], heap)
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
	header, headerOK := picture.readHeader(file)
	if kind == .Header {
		return headerOK
	}
	decoded := decoder.decodeFile(webp, file, 64, 64)
	if kind != .GIF || !headerOK || !picture.Header_isWithinLimits(header, .Play) {
		return decoded.result == .Shown
	}
	// What Mode.Play does.
	gif: decoder.GIF
	if decoder.GIF_open(&gif, file, header.width, header.height) {
		for _ in 0 ..< 2 {
			for decoder.GIF_findPicture(&gif) && decoder.GIF_drawPicture(&gif) {}
			decoder.GIF_rewind(&gif)
		}
	}
	return decoded.result == .Shown
}

// One test picture with one to eight changes, by the number alone.
@(private)
makeCase :: proc(number: int, pictures: [][]u8, allocator: runtime.Allocator) -> []u8 {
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
	if picture.formatOf(file) == .PNG && rand.int_max(10) != 0 {
		repairChecksums(file)
	}
	return file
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
