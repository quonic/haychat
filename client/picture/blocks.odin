package picture

// What the client and the picture decoder (picture-decoder/, a program of its own) agree on
// (#142, docs/plan/2026-12-24-image-previews.md sections 3 and 4): the limits, the kinds of
// work and the blocks the two sides send each other over the decoder's standard input and
// output.
//
// The client starts one decoder for each picture (client/picturehost), writes a Request and
// the file, and reads an Answer and the pixels. The decoder may be under someone else's
// control by then, so the client believes nothing that Answer_isValid and Frame_isValid have
// not checked.

PROGRAM_NAME :: "haychat-picture-decoder"

// The first four bytes of every block: "HCP" and the version of the blocks. A decoder left
// over from another HayChat answers with its own version, whatever it was asked. Raise
// PROTOCOL_VERSION with every change to a block, a value in it or what the decoder does.
PROTOCOL_VERSION :: 2
MAGIC :: u32(PROTOCOL_VERSION) << 24 | 'P' << 16 | 'C' << 8 | 'H'

FILE_BYTES_MAX :: 32 << 20
// Width and height, each: the most a WebP can have.
SIDE_MAX :: 16_383
// The largest box the client may ask a picture to be fitted into.
BOX_SIDE_MAX :: 4096
// How many pixels a picture may have goes by the memory its decoder needs for each, so that the
// largest one fits MODE_MEMORY_BYTES together with a file of FILE_BYTES_MAX (Header.pixelsMax).
// JPEG and lossy WebP: many phones take pictures of 24 megapixels.
PHOTO_PIXELS_MAX :: 25_000_000
// PNG, GIF, lossless WebP, and JPEG with four colours (ink).
PIXELS_MAX :: 16_000_000
// PNG and JPEG with more than 8 bits for each colour: a screenshot of 3840 x 2160 has 8.3.
DEEP_PIXELS_MAX :: 9_000_000
PLAYING_PIXELS_MAX :: 4_000_000

// A GIF's picture that asks to be shown for less than this is shown for
// ANIMATION_DEFAULT_DELAY_MS, as in browsers.
ANIMATION_MIN_DELAY_MS :: 20
ANIMATION_DEFAULT_DELAY_MS :: 100
// Pictures shorter than this are joined with the next one before they are sent: the window
// changes its GIFs at most that often.
ANIMATION_BEAT_MS :: 33

// The decoder's first argument: it must know its memory limit before it reads anything.
Mode :: enum u8 {
	// One picture: the file's only one, or an animation's first.
	Show,
	// A GIF's pictures one after the other, for as long as the client reads them.
	Play,
	// The lock-down and four built-in pictures, before the first picture (CheckAnswer).
	Check,
}

@(rodata)
MODE_ARGUMENTS := [Mode]cstring {
	.Show  = "show",
	.Play  = "play",
	.Check = "check",
}

// The memory a decoder may use beyond what it has when it is locked down. The kernel enforces it
// (RLIMIT_AS on Linux, the job on Windows).
@(rodata)
MODE_MEMORY_BYTES := [Mode]int {
	.Show  = 256 << 20,
	.Play  = 96 << 20,
	.Check = 96 << 20,
}

// Windows: the job's limit has this on top, for what a decoder has before it is locked down. The
// job counts from the start.
WINDOWS_START_MEMORY_BYTES :: 16 << 20

// The decoder's exit code when it could not lock itself down.
EXIT_NOT_LOCKED_DOWN :: 3

// All numbers are little-endian. Request is followed by fileLength bytes, the file.
Request :: struct #packed {
	magic:      u32le,
	boxWidth:   u16le,
	boxHeight:  u16le,
	fileLength: u32le,
}
#assert(size_of(Request) == 12)

AnswerResult :: enum u8 {
	// The pixels follow.
	Shown          = 0,
	// The decoder cannot read the file.
	Failed         = 1,
	// Over a limit above; nothing was decoded.
	TooLarge       = 2,
	// Not one of the four formats, or its header says nothing that makes sense, or a kind of JPEG
	// nobody uses.
	NotAPicture    = 3,
	// A WebP picture, and libwebp is not installed.
	MissingLibrary = 4,
}

// For Shown, width * height * 4 bytes follow: red, green, blue and alpha, the alpha not
// multiplied in. For Mode.Play a Frame and as many bytes follow for each picture instead.
Answer :: struct #packed {
	magic:      u32le,
	result:     u8, // AnswerResult
	format:     u8, // Format
	// 1 when Mode.Play can play the file.
	animated:   u8,
	// The picture's own size, after its EXIF orientation is applied.
	realWidth:  u16le,
	realHeight: u16le,
	// The size it was shrunk to, inside the request's box.
	width:      u16le,
	height:     u16le,
}
#assert(size_of(Answer) == 15)

Frame :: struct #packed {
	delayMS: u16le, // at least ANIMATION_BEAT_MS
}
#assert(size_of(Frame) == 2)

// What was not refused to a decoder that is locked down. Only the lock-down's own error counts as
// refused: any other one says that the system looked at the request.
Escape :: enum u8 {
	OpenFile         = 0,
	OpenSocket       = 1,
	WriteToError     = 2, // Linux
	ExecutableMemory = 3,
	// Windows: it got the token for callers without a name.
	AnonymousToken   = 4,
	// Windows: the job, one of the rules for the process or its integrity is not as it should be.
	MissingRule      = 5,
	// Windows: it still holds a token, or something from the start that leads out of the process.
	HandleLeft       = 6,
}
Escapes :: distinct bit_set[Escape;u8]

// Mode.Check's answer; there is no request.
CheckAnswer :: struct #packed {
	magic:       u32le,
	escapes:     Escapes, // must be empty
	decoded:     Formats, // the built-in pictures that came out right
	// WebPGetDecoderVersion, such as 0x010600; 0 without libwebp.
	webpVersion: u32le,
}
#assert(size_of(CheckAnswer) == 10)

Request_isValid :: proc(request: Request) -> bool {
	return(
		u32(request.magic) == MAGIC &&
		request.boxWidth >= 1 &&
		request.boxWidth <= BOX_SIDE_MAX &&
		request.boxHeight >= 1 &&
		request.boxHeight <= BOX_SIDE_MAX &&
		request.fileLength >= 1 &&
		request.fileLength <= FILE_BYTES_MAX \
	)
}

// Whether the client may believe an answer to a request with this box. The caller has looked
// at the magic number (magicIsOfOtherVersion). Only for a valid Shown answer may it read
// width * height * 4 bytes of pixels.
Answer_isValid :: proc(answer: Answer, boxWidth, boxHeight: int) -> bool {
	if u32(answer.magic) != MAGIC || answer.result > u8(max(AnswerResult)) {
		return false
	}
	if answer.format > u8(max(Format)) || answer.animated > 1 {
		return false
	}
	if AnswerResult(answer.result) != .Shown {
		return true
	}
	return(
		answer.realWidth >= 1 &&
		answer.realWidth <= SIDE_MAX &&
		answer.realHeight >= 1 &&
		answer.realHeight <= SIDE_MAX &&
		answer.width >= 1 &&
		int(answer.width) <= boxWidth &&
		answer.height >= 1 &&
		int(answer.height) <= boxHeight \
	)
}

// Whether the client may believe what comes before an animation's picture. A shorter time than a
// decoder ever sends would keep the client busy with nothing else.
Frame_isValid :: proc(frame: Frame) -> bool {
	return frame.delayMS >= ANIMATION_BEAT_MS
}

// A block from a decoder that belongs to another HayChat, as after an update while the
// client was running.
magicIsOfOtherVersion :: proc(magic: u32le) -> bool {
	return u32(magic) & 0xff_ffff == MAGIC & 0xff_ffff && u32(magic) != MAGIC
}

// The size a picture is shrunk to so that it fits the box. It never grows.
fitInBox :: proc(width, height, boxWidth, boxHeight: int) -> (fitWidth, fitHeight: int) {
	if width <= boxWidth && height <= boxHeight {
		return width, height
	}
	if width * boxHeight > height * boxWidth {
		return boxWidth, max(1, height * boxWidth / width)
	}
	return max(1, width * boxHeight / height), boxHeight
}
