package vpx

// A binding to HayChat's C wrapper around libvpx's VP9 encoder and decoder and libyuv's
// conversion and scaling (native/haychat_video.{h,c}, #89 V18, #206), loaded at runtime with
// core:dynlib, so the client neither links them nor needs them to start: chat and voice work
// without video, and the camera and screen buttons say why. Like client/opus and
// client/webrtcapm, this package must not import HayChat types.
//
// libvpx's configuration structs change between versions and its control calls are variadic,
// so HayChat binds the wrapper's small fixed ABI (prefix hcv_) instead of libvpx itself. On
// Linux deploy/build-linux-video.sh links it against the system's libvpx and libyuv; on Windows
// deploy/build-windows-video.sh links pinned source builds of both into the DLL.
//
// The library is looked for in HAYCHAT_VIDEO_LIBRARY (a path, for tests and dev builds), then
// next to the executable, then by name on the loader's search path.

import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

Encoder :: struct {}
Decoder :: struct {}

// HCV_ABI_VERSION in native/haychat_video.h.
ABI_VERSION :: 2
MAX_TEMPORAL_LAYERS :: 3
// Pictures are 16..MAX_SIZE pixels on each side.
MIN_SIZE :: 16
MAX_SIZE :: 8192
// The decoder's default size limit: the largest picture a server lets a stream send
// (common.VIDEO_SETTINGS_WIDTH_MAX and VIDEO_SETTINGS_HEIGHT_MAX; this package must not import
// HayChat types, so client/video_test.odin checks that they agree).
DECODE_DEFAULT_MAX_WIDTH :: 3840
DECODE_DEFAULT_MAX_HEIGHT :: 2160
// HCV_MAX_FRAME_BYTES: the encoder encodes a picture again, coarser, when its frame is larger
// than this (#351). It is common.VIDEO_E2EE_FRAME_MAX_BYTES, what a sealed frame may hold, so
// that nothing the encoder makes is too large to send; client/video_engine.odin asserts that, and
// frame_limit_test.odin compares this package's numbers with the header's.
MAX_FRAME_BYTES :: 1048558
// HCV_MAX_ENCODES_PER_FRAME: how often it encodes one picture for that, at most.
MAX_ENCODES_PER_FRAME :: 3
// The encoder's bitrate range, in kbps.
MIN_KBPS :: 20
MAX_KBPS :: 100000

LIBRARY_PATH_ENV :: "HAYCHAT_VIDEO_LIBRARY"

// HCV_KIND_*: what an encoder is tuned for.
Kind :: enum i32 {
	Camera = 0,
	Screen = 1,
}

// HCV_FORMAT_*, named by byte order in memory (BGRA is DXGI's B8G8R8A8 and SDL's ARGB8888 on
// little-endian machines); the X forms ignore the fourth byte.
PixelFormat :: enum i32 {
	I420 = 0,
	NV12 = 1,
	YUY2 = 2,
	BGRA = 3,
	RGBA = 4,
	BGRX = 5,
	RGBX = 6,
}

// HCV_FRAME_*; the same bits as the video fragment header's flags.
FrameFlag :: enum u32 {
	Keyframe    = 0,
	// Depends only on the base temporal layer: a viewer may move up a layer here.
	LayerSync   = 1,
	// No later frame references it.
	Discardable = 2,
}
FrameFlags :: distinct bit_set[FrameFlag;u32]

// HcvEncoderConfig.
EncoderConfig :: struct {
	kind:           Kind,
	width:          i32,
	height:         i32,
	fps:            i32,
	targetKbps:     i32,
	// 1..MAX_TEMPORAL_LAYERS; 3 is L1T3.
	temporalLayers: i32,
	// 0 is min(cores, 4).
	threads:        i32,
	// libvpx's cpu-used, -9..9; 0 takes the kind's default (7 camera, 8 screen).
	cpuUsed:        i32,
}

// HcvImage: an I420 picture, read only.
Image :: struct {
	planes:   [3][^]u8,
	strides:  [3]i32,
	width:    i32,
	height:   i32,
	reserved: i32,
}

// HcvI420Buffer: an I420 picture to write into.
I420Buffer :: struct {
	planes:   [3][^]u8,
	strides:  [3]i32,
	width:    i32,
	height:   i32,
	reserved: i32,
}

// HcvSourceImage: planes[0] only for packed formats, Y and UV for NV12, Y, U, V for I420.
SourceImage :: struct {
	format:    PixelFormat,
	width:     i32,
	height:    i32,
	reserved:  i32,
	planes:    [3][^]u8,
	strides:   [3]i32,
	reserved2: i32,
}

// HcvEncodedFrame: borrowed for the duration of the callback.
EncodedFrame :: struct {
	data:       [^]u8,
	size:       i32,
	flags:      FrameFlags,
	temporalID: i32,
	// How often the picture was encoded: more than once when its frame was larger than
	// MAX_FRAME_BYTES, 0 from a library that never does that (built before #351).
	encodes:    i32,
	pts:        i64,
}

EncodedFrameCallback :: #type proc "c" (userdata: rawptr, frame: ^EncodedFrame)

#assert(size_of(EncoderConfig) == 32)
#assert(size_of(Image) == 48)
#assert(size_of(I420Buffer) == 48)
#assert(size_of(SourceImage) == 56)
#assert(size_of(EncodedFrame) == 32)

// Every symbol the client calls. Field names are the C names without the "hcv_" prefix,
// which is what dynlib.initialize_symbols looks up.
Symbols :: struct {
	abi_version:          proc "c" () -> i32,
	vpx_version:          proc "c" () -> cstring,
	yuv_version:          proc "c" () -> i32,
	encoder_create:       proc "c" (
		config: ^EncoderConfig,
		error: [^]u8,
		errorSize: i32,
	) -> ^Encoder,
	encoder_reconfigure:  proc "c" (encoder: ^Encoder, config: ^EncoderConfig) -> i32,
	encoder_set_bitrate:  proc "c" (encoder: ^Encoder, targetKbps: i32) -> i32,
	encoder_encode:       proc "c" (
		encoder: ^Encoder,
		image: ^Image,
		pts: i64,
		forceKeyframe: i32,
		callback: EncodedFrameCallback,
		userdata: rawptr,
	) -> i32,
	encoder_error:        proc "c" (encoder: ^Encoder) -> cstring,
	encoder_destroy:      proc "c" (encoder: ^Encoder),
	decoder_create:       proc "c" (
		threads: i32,
		maxWidth: i32,
		maxHeight: i32,
		error: [^]u8,
		errorSize: i32,
	) -> ^Decoder,
	decoder_decode:       proc "c" (
		decoder: ^Decoder,
		data: [^]u8,
		size: i32,
		out: ^Image,
		corrupted: ^i32,
	) -> i32,
	decoder_error:        proc "c" (decoder: ^Decoder) -> cstring,
	decoder_destroy:      proc "c" (decoder: ^Decoder),
	convert_scratch_size: proc "c" (sourceWidth: i32, sourceHeight: i32) -> i64,
	convert_to_i420:      proc "c" (
		source: ^SourceImage,
		destination: ^I420Buffer,
		scratch: [^]u8,
		scratchSize: i64,
	) -> i32,
	__handle:             dynlib.Library,
}

// Must list Symbols' fields in order; the build scripts' export lists hold the same names.
SYMBOL_NAMES :: [?]string {
	"abi_version",
	"vpx_version",
	"yuv_version",
	"encoder_create",
	"encoder_reconfigure",
	"encoder_set_bitrate",
	"encoder_encode",
	"encoder_error",
	"encoder_destroy",
	"decoder_create",
	"decoder_decode",
	"decoder_error",
	"decoder_destroy",
	"convert_scratch_size",
	"convert_to_i420",
}

when ODIN_OS == .Windows {
	LIBRARY_NAMES :: [?]string{"haychat-video.dll"}
	PATH_SEPARATOR :: "\\"
} else when ODIN_OS == .Darwin {
	LIBRARY_NAMES :: [?]string{"libhaychat-video.dylib"}
	PATH_SEPARATOR :: "/"
} else {
	LIBRARY_NAMES :: [?]string{"libhaychat-video.so"}
	PATH_SEPARATOR :: "/"
}

ERROR_BUFFER_SIZE :: 512

// One loaded copy of the wrapper. The error text lives in a fixed buffer so callers can borrow
// it without owning an allocation.
Library :: struct {
	using symbols: Symbols,
	loaded:        bool,
	errorBuffer:   [ERROR_BUFFER_SIZE]u8,
	errorLength:   int,
	versionBuffer: [64]u8,
	versionLength: int,
}

Library_error :: proc(lib: ^Library) -> string {
	return string(lib.errorBuffer[:lib.errorLength])
}

@(private)
Library_setError :: proc(lib: ^Library, format: string, args: ..any) {
	text := fmt.bprintf(lib.errorBuffer[:], format, ..args)
	lib.errorLength = len(text)
}

// Library_loadPath opens one library file and checks that every symbol the client calls is
// present and that its ABI version matches. A library that fails either is unloaded again, so
// a half-filled table is never used. On Linux the wrapper needs the system's libvpx and
// libyuv; when one is missing the loader's error names it.
Library_loadPath :: proc(lib: ^Library, path: string) -> bool {
	if lib.loaded {
		return true
	}
	lib.symbols = {}
	_, ok := dynlib.initialize_symbols(&lib.symbols, path, "hcv_")
	if lib.symbols.__handle == nil {
		Library_setError(lib, "Video codec not found (%s: %s)", path, dynlib.last_error())
		return false
	}
	missing := Symbols_firstMissing(&lib.symbols)
	if !ok || missing != "" {
		Library_setError(lib, "Video codec at %s lacks hcv_%s", path, missing)
		Library_unloadHandle(lib)
		return false
	}
	if abi := lib.abi_version(); abi != ABI_VERSION {
		Library_setError(lib, "Video codec at %s has ABI %d, not %d", path, abi, ABI_VERSION)
		Library_unloadHandle(lib)
		return false
	}
	version := fmt.bprintf(
		lib.versionBuffer[:],
		"libvpx %s, libyuv %d",
		string(lib.vpx_version()),
		lib.yuv_version(),
	)
	lib.versionLength = len(version)
	lib.loaded = true
	lib.errorLength = 0
	return true
}

@(private)
Library_unloadHandle :: proc(lib: ^Library) {
	_ = dynlib.unload_library(lib.symbols.__handle)
	lib.symbols = {}
}

// Library_loadDefault tries HAYCHAT_VIDEO_LIBRARY, then the copy next to the executable (the
// one the release archive ships), then the platform's library name.
Library_loadDefault :: proc(lib: ^Library) -> bool {
	if path := os.get_env(LIBRARY_PATH_ENV, context.temp_allocator); path != "" {
		return Library_loadPath(lib, path)
	}
	firstError: [ERROR_BUFFER_SIZE]u8
	firstErrorLength := 0
	exeDir, dirErr := os.get_executable_directory(context.temp_allocator)
	if dirErr == nil && exeDir != "" {
		for name in LIBRARY_NAMES {
			path := strings.concatenate({exeDir, PATH_SEPARATOR, name}, context.temp_allocator)
			if !os.exists(path) {
				continue
			}
			if Library_loadPath(lib, path) {
				return true
			}
			// A copy that is there but does not load (on Linux: no libvpx or libyuv)
			// explains more than "not found" by name.
			if firstErrorLength == 0 {
				firstErrorLength = copy(firstError[:], Library_error(lib))
			}
		}
	}
	for name in LIBRARY_NAMES {
		if Library_loadPath(lib, name) {
			return true
		}
		if firstErrorLength == 0 {
			firstErrorLength = copy(firstError[:], Library_error(lib))
		}
	}
	lib.errorLength = copy(lib.errorBuffer[:], firstError[:firstErrorLength])
	return false
}

Library_unload :: proc(lib: ^Library) {
	if lib.loaded && lib.symbols.__handle != nil {
		_ = dynlib.unload_library(lib.symbols.__handle)
	}
	lib.symbols = {}
	lib.loaded = false
}

@(private)
Symbols_firstMissing :: proc(symbols: ^Symbols) -> string {
	pointers := [?]rawptr {
		rawptr(symbols.abi_version),
		rawptr(symbols.vpx_version),
		rawptr(symbols.yuv_version),
		rawptr(symbols.encoder_create),
		rawptr(symbols.encoder_reconfigure),
		rawptr(symbols.encoder_set_bitrate),
		rawptr(symbols.encoder_encode),
		rawptr(symbols.encoder_error),
		rawptr(symbols.encoder_destroy),
		rawptr(symbols.decoder_create),
		rawptr(symbols.decoder_decode),
		rawptr(symbols.decoder_error),
		rawptr(symbols.decoder_destroy),
		rawptr(symbols.convert_scratch_size),
		rawptr(symbols.convert_to_i420),
	}
	#assert(len(pointers) == len(SYMBOL_NAMES))
	names := SYMBOL_NAMES
	for pointer, index in pointers {
		if pointer == nil {
			return names[index]
		}
	}
	return ""
}

// ── Process-wide library ──────────────────────────────────────────

// The wrapper is loaded once per process and never unloaded, because encoders and decoders
// may outlive any one call.
@(private)
defaultLibrary: Library
@(private)
defaultLibraryMutex: sync.Mutex
@(private)
defaultLibraryAttempted: bool

// load opens the wrapper for the whole process. It is safe to call from any thread and as
// often as wanted: only the first call touches the disk, and later calls return its result.
load :: proc() -> bool {
	sync.mutex_lock(&defaultLibraryMutex)
	defer sync.mutex_unlock(&defaultLibraryMutex)
	if !defaultLibraryAttempted {
		defaultLibraryAttempted = true
		_ = Library_loadDefault(&defaultLibrary)
	}
	return defaultLibrary.loaded
}

isLoaded :: proc() -> bool {
	sync.mutex_lock(&defaultLibraryMutex)
	defer sync.mutex_unlock(&defaultLibraryMutex)
	return defaultLibrary.loaded
}

// loadError explains why load failed. Empty when the library is loaded or load was never
// called.
loadError :: proc() -> string {
	sync.mutex_lock(&defaultLibraryMutex)
	defer sync.mutex_unlock(&defaultLibraryMutex)
	return Library_error(&defaultLibrary)
}

// builtVersion names the libvpx the wrapper runs with and the libyuv it was built with, such
// as "libvpx v1.17.0, libyuv 1922"; empty when not loaded.
builtVersion :: proc() -> string {
	sync.mutex_lock(&defaultLibraryMutex)
	defer sync.mutex_unlock(&defaultLibraryMutex)
	return string(defaultLibrary.versionBuffer[:defaultLibrary.versionLength])
}

// ── Encoder ───────────────────────────────────────────────────────

// encoderCreate makes a VP9 encoder (libvpx allocates it); free it with encoderDestroy. Nil
// when the library is not loaded or creation fails; the reason is then in the returned
// string, which borrows errorBuffer.
encoderCreate :: proc(
	config: EncoderConfig,
	errorBuffer: []u8,
) -> (
	encoder: ^Encoder,
	errorText: string,
) {
	if !isLoaded() {
		return nil, "video codec not loaded"
	}
	config := config
	encoder = defaultLibrary.encoder_create(
		&config,
		raw_data(errorBuffer),
		i32(len(errorBuffer)),
	)
	if encoder == nil && len(errorBuffer) > 0 {
		errorText = string(cstring(raw_data(errorBuffer)))
	}
	return
}

encoderDestroy :: proc(encoder: ^Encoder) {
	if encoder != nil && isLoaded() {
		defaultLibrary.encoder_destroy(encoder)
	}
}

// encoderReconfigure applies a new configuration: a change of kind, size, layers, threads or
// cpu-used starts the encoder again (its next frame is a keyframe).
encoderReconfigure :: proc(encoder: ^Encoder, config: EncoderConfig) -> bool {
	config := config
	return defaultLibrary.encoder_reconfigure(encoder, &config) == 0
}

encoderSetBitrate :: proc(encoder: ^Encoder, targetKbps: int) -> bool {
	return defaultLibrary.encoder_set_bitrate(encoder, i32(targetKbps)) == 0
}

// encoderEncode encodes one picture of the configured size and calls callback (on this
// thread, before returning) with each frame the encoder puts out. Returns how many frames, or
// -1 on an error (encoderError says which).
encoderEncode :: proc(
	encoder: ^Encoder,
	image: Image,
	pts: i64,
	forceKeyframe: bool,
	callback: EncodedFrameCallback,
	userdata: rawptr,
) -> int {
	image := image
	result := defaultLibrary.encoder_encode(
		encoder,
		&image,
		pts,
		forceKeyframe ? 1 : 0,
		callback,
		userdata,
	)
	return result < 0 ? -1 : int(result)
}

// encoderError is the last error's text, valid until the next call on this encoder.
encoderError :: proc(encoder: ^Encoder) -> string {
	return string(defaultLibrary.encoder_error(encoder))
}

// ── Decoder ───────────────────────────────────────────────────────

// HCV_ERROR_TOO_LARGE.
@(private)
ERROR_TOO_LARGE :: -5

DecodeResult :: enum {
	Picture,
	NoPicture,
	Error,
	// The frame declares a picture above the decoder's limit; libvpx never saw it.
	TooLarge,
}

// decoderCreate makes a VP9 decoder that refuses any frame wider than maxWidth or taller than
// maxHeight (MIN_SIZE..MAX_SIZE) before libvpx reads it: frames come from other peers, and
// VP9 lets one declare 65536x65536, which libvpx would allocate for.
decoderCreate :: proc(
	threads: int,
	errorBuffer: []u8,
	maxWidth := DECODE_DEFAULT_MAX_WIDTH,
	maxHeight := DECODE_DEFAULT_MAX_HEIGHT,
) -> (
	decoder: ^Decoder,
	errorText: string,
) {
	if !isLoaded() {
		return nil, "video codec not loaded"
	}
	decoder = defaultLibrary.decoder_create(
		i32(threads),
		i32(maxWidth),
		i32(maxHeight),
		raw_data(errorBuffer),
		i32(len(errorBuffer)),
	)
	if decoder == nil && len(errorBuffer) > 0 {
		errorText = string(cstring(raw_data(errorBuffer)))
	}
	return
}

decoderDestroy :: proc(decoder: ^Decoder) {
	if decoder != nil && isLoaded() {
		defaultLibrary.decoder_destroy(decoder)
	}
}

// decoderDecode decodes one whole frame (or superframe). On .Picture, image points into the
// decoder's own buffers, valid until the next decode or decoderDestroy. corrupted is libvpx's
// report of a picture decoded against a missing reference. .TooLarge: a frame in data declares
// a picture above the decoder's limit, refused before libvpx saw it.
decoderDecode :: proc(
	decoder: ^Decoder,
	data: []u8,
) -> (
	image: Image,
	result: DecodeResult,
	corrupted: bool,
) {
	if len(data) == 0 || len(data) > int(max(i32)) {
		return {}, .Error, false
	}
	corruptedFlag: i32
	status := defaultLibrary.decoder_decode(
		decoder,
		raw_data(data),
		i32(len(data)),
		&image,
		&corruptedFlag,
	)
	switch {
	case status == ERROR_TOO_LARGE:
		result = .TooLarge
	case status < 0:
		result = .Error
	case status == 0:
		result = .NoPicture
	case:
		result = .Picture
	}
	return image, result, corruptedFlag != 0
}

decoderError :: proc(decoder: ^Decoder) -> string {
	return string(defaultLibrary.decoder_error(decoder))
}

// ── Conversion ────────────────────────────────────────────────────

// convertScratchSize is the scratch convertToI420 needs to scale a source of this size.
convertScratchSize :: proc(sourceWidth, sourceHeight: int) -> int {
	if !isLoaded() {
		return 0
	}
	return int(defaultLibrary.convert_scratch_size(i32(sourceWidth), i32(sourceHeight)))
}

// convertToI420 converts source into destination's size, scaling with libyuv's box filter
// when the sizes differ (through scratch unless the source is I420). No allocation.
convertToI420 :: proc(source: SourceImage, destination: I420Buffer, scratch: []u8) -> bool {
	source := source
	destination := destination
	result := defaultLibrary.convert_to_i420(
		&source,
		&destination,
		raw_data(scratch),
		i64(len(scratch)),
	)
	return result == 0
}
