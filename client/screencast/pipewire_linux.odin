#+build linux
package screencast

// A binding to HayChat's PipeWire screen stream wrapper (native/haychat_screencast.{h,c},
// prefix hcs_), loaded at runtime with core:dynlib so the client neither links libpipewire
// nor needs it to start: without it only the Wayland screen share is unavailable, and
// pipewireLoadError says why. The wrapper is looked for in HAYCHAT_SCREENCAST_LIBRARY (a path,
// for tests and dev builds), then next to the executable, then by name on the loader's search
// path; deploy/build-linux-screencast.sh builds it against the system's libpipewire-0.3.

import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// HCS_ABI_VERSION in native/haychat_screencast.h.
PIPEWIRE_ABI_VERSION :: 2
PIPEWIRE_LIBRARY_PATH_ENV :: "HAYCHAT_SCREENCAST_LIBRARY"
PIPEWIRE_LIBRARY_NAME :: "libhaychat-screencast.so"

PipeWireStream :: struct {}

// HCS_FORMAT_*: the same numbers as client/vpx's PixelFormat.
PixelFormat :: enum i32 {
	None = 0,
	NV12 = 1,
	BGRA = 3,
	RGBA = 4,
	BGRX = 5,
	RGBX = 6,
}

// HCS_STATE_*.
PipeWireState :: enum i32 {
	Connecting = 0,
	Streaming  = 1,
	// The producer went away: the user stopped sharing, the window closed.
	Ended      = 2,
	Error      = 3,
}

// HcsStreamConfig.
PipeWireStreamConfig :: struct {
	// Owned by the stream from pipewireStreamOpen on, also when it fails.
	fd:        i32,
	nodeID:    u32,
	fps:       i32,
	maxWidth:  i32,
	maxHeight: i32,
	reserved:  [3]i32,
}

// HcsFrame: lent until the next pipewireStreamNextFrame that returns a frame, or close.
PipeWireFrame :: struct {
	format:   PixelFormat,
	width:    i32,
	height:   i32,
	reserved: i32,
	planes:   [2][^]u8,
	strides:  [2]i32,
	sequence: u64,
}

// HcsStats.
PipeWireStats :: struct {
	buffers:          u64,
	frames:           u64,
	skippedEmpty:     u64,
	skippedCorrupted: u64,
	skippedInvalid:   u64,
	formatChanges:    u64,
	format:           PixelFormat,
	width:            i32,
	height:           i32,
	reserved:         i32,
}

#assert(size_of(PipeWireStreamConfig) == 32)
#assert(size_of(PipeWireFrame) == 48)
#assert(size_of(PipeWireStats) == 64)

// Field names are the C names without the "hcs_" prefix (dynlib.initialize_symbols).
@(private)
PipeWireSymbols :: struct {
	abi_version:       proc "c" () -> i32,
	pipewire_version:  proc "c" () -> cstring,
	stream_open:       proc "c" (
		config: ^PipeWireStreamConfig,
		error: [^]u8,
		errorSize: i32,
	) -> ^PipeWireStream,
	stream_next_frame: proc "c" (
		stream: ^PipeWireStream,
		frame: ^PipeWireFrame,
		timeoutMS: i32,
	) -> i32,
	stream_state:      proc "c" (stream: ^PipeWireStream, error: [^]u8, errorSize: i32) -> i32,
	stream_stats:      proc "c" (stream: ^PipeWireStream, stats: ^PipeWireStats),
	// What the stream's copy does with 10 bits per colour, for the tests.
	convert_10_bit:    proc "c" (
		spaFormat: u32,
		destination: [^]u8,
		destinationStride: i32,
		source: [^]u8,
		sourceStride: i32,
		width: i32,
		height: i32,
	) -> PixelFormat,
	stream_close:      proc "c" (stream: ^PipeWireStream),
	__handle:          dynlib.Library,
}

@(private)
pipewireSymbolsComplete :: proc(symbols: ^PipeWireSymbols) -> bool {
	count :: (size_of(PipeWireSymbols) - size_of(dynlib.Library)) / size_of(rawptr)
	#assert(offset_of(PipeWireSymbols, __handle) == count * size_of(rawptr))
	pointers := cast([^]rawptr)rawptr(symbols)
	for index in 0 ..< count {
		if pointers[index] == nil {
			return false
		}
	}
	return true
}

@(private)
PipeWireLibrary :: struct {
	symbols:       PipeWireSymbols,
	loaded:        bool,
	attempted:     bool,
	errorBuffer:   [512]u8,
	errorLength:   int,
	versionBuffer: [64]u8,
	versionLength: int,
}

// Loaded once per process and never unloaded, like client/vpx.
@(private)
pipewireLibrary: PipeWireLibrary
@(private)
pipewireLibraryMutex: sync.Mutex

@(private)
pipewireLoadPath :: proc(lib: ^PipeWireLibrary, path: string) -> bool {
	lib.symbols = {}
	_, _ = dynlib.initialize_symbols(&lib.symbols, path, "hcs_")
	if lib.symbols.__handle == nil {
		lib.errorLength = len(
			fmt.bprintf(
				lib.errorBuffer[:],
				"Screen capture library not found (%s: %s)",
				path,
				dynlib.last_error(),
			),
		)
		return false
	}
	// Before the other symbols: a library of another version may lack some of them.
	if lib.symbols.abi_version != nil && lib.symbols.abi_version() != PIPEWIRE_ABI_VERSION {
		lib.errorLength = len(
			fmt.bprintf(
				lib.errorBuffer[:],
				"Screen capture library at %s has ABI %d, not %d",
				path,
				lib.symbols.abi_version(),
				PIPEWIRE_ABI_VERSION,
			),
		)
		_ = dynlib.unload_library(lib.symbols.__handle)
		lib.symbols = {}
		return false
	}
	if !pipewireSymbolsComplete(&lib.symbols) {
		lib.errorLength = len(
			fmt.bprintf(lib.errorBuffer[:], "Screen capture library at %s is incomplete", path),
		)
		_ = dynlib.unload_library(lib.symbols.__handle)
		lib.symbols = {}
		return false
	}
	lib.versionLength = len(
		fmt.bprintf(
			lib.versionBuffer[:],
			"libpipewire %s",
			string(lib.symbols.pipewire_version()),
		),
	)
	lib.loaded = true
	lib.errorLength = 0
	return true
}

@(private)
pipewireLoadDefault :: proc(lib: ^PipeWireLibrary) -> bool {
	if path := os.get_env(PIPEWIRE_LIBRARY_PATH_ENV, context.temp_allocator); path != "" {
		return pipewireLoadPath(lib, path)
	}
	firstError: [512]u8
	firstErrorLength := 0
	exeDir, dirErr := os.get_executable_directory(context.temp_allocator)
	if dirErr == nil && exeDir != "" {
		path := strings.concatenate({exeDir, "/", PIPEWIRE_LIBRARY_NAME}, context.temp_allocator)
		if os.exists(path) {
			if pipewireLoadPath(lib, path) {
				return true
			}
			// A copy that is there but does not load (no libpipewire) says more than "not
			// found" by name.
			firstErrorLength = copy(firstError[:], lib.errorBuffer[:lib.errorLength])
		}
	}
	if pipewireLoadPath(lib, PIPEWIRE_LIBRARY_NAME) {
		return true
	}
	if firstErrorLength > 0 {
		lib.errorLength = copy(lib.errorBuffer[:], firstError[:firstErrorLength])
	}
	return false
}

// pipewireLoad opens the wrapper for the whole process; safe from any thread, and only the
// first call touches the disk.
pipewireLoad :: proc() -> bool {
	sync.mutex_lock(&pipewireLibraryMutex)
	defer sync.mutex_unlock(&pipewireLibraryMutex)
	if !pipewireLibrary.attempted {
		pipewireLibrary.attempted = true
		_ = pipewireLoadDefault(&pipewireLibrary)
	}
	return pipewireLibrary.loaded
}

// Why pipewireLoad failed; empty when loaded or never tried.
pipewireLoadError :: proc() -> string {
	sync.mutex_lock(&pipewireLibraryMutex)
	defer sync.mutex_unlock(&pipewireLibraryMutex)
	return string(pipewireLibrary.errorBuffer[:pipewireLibrary.errorLength])
}

// The libpipewire version the wrapper runs with, such as "libpipewire 1.4.9"; empty when not
// loaded.
pipewireVersion :: proc() -> string {
	sync.mutex_lock(&pipewireLibraryMutex)
	defer sync.mutex_unlock(&pipewireLibraryMutex)
	return string(pipewireLibrary.versionBuffer[:pipewireLibrary.versionLength])
}

// pipewireStreamOpen connects to config.fd (taking it, also on failure) and starts the stream
// to config.nodeID. Nil on failure, with the reason in errorText (borrowing errorBuffer).
pipewireStreamOpen :: proc(
	config: PipeWireStreamConfig,
	errorBuffer: []u8,
) -> (
	stream: ^PipeWireStream,
	errorText: string,
) {
	if !pipewireLoad() {
		if config.fd >= 0 {
			closeFD(config.fd)
		}
		return nil, string(errorBuffer[:copy(errorBuffer, pipewireLoadError())])
	}
	config := config
	scratch: [256]u8
	buffer := errorBuffer if len(errorBuffer) > 0 else scratch[:]
	stream = pipewireLibrary.symbols.stream_open(&config, &buffer[0], i32(len(buffer)))
	if stream == nil && len(errorBuffer) > 0 {
		errorText = string(errorBuffer[:cstringLength(errorBuffer)])
	}
	return
}

PipeWireNextResult :: enum {
	Frame,
	NoFrame,
	// Ended or failed: pipewireStreamState says which and why.
	Ended,
}

pipewireStreamNextFrame :: proc(
	stream: ^PipeWireStream,
	frame: ^PipeWireFrame,
	timeoutMS: int,
) -> PipeWireNextResult {
	result := pipewireLibrary.symbols.stream_next_frame(stream, frame, i32(max(timeoutMS, 0)))
	switch {
	case result > 0:
		return .Frame
	case result == 0:
		return .NoFrame
	}
	return .Ended
}

// The stream's state, with the reason for Ended and Error in buffer.
pipewireStreamState :: proc(
	stream: ^PipeWireStream,
	buffer: []u8,
) -> (
	state: PipeWireState,
	reason: string,
) {
	if len(buffer) == 0 {
		return PipeWireState(pipewireLibrary.symbols.stream_state(stream, nil, 0)), ""
	}
	state = PipeWireState(
		pipewireLibrary.symbols.stream_state(stream, &buffer[0], i32(len(buffer))),
	)
	return state, string(buffer[:cstringLength(buffer)])
}

pipewireStreamStats :: proc(stream: ^PipeWireStream) -> (stats: PipeWireStats) {
	pipewireLibrary.symbols.stream_stats(stream, &stats)
	return
}

pipewireStreamClose :: proc(stream: ^PipeWireStream) {
	if stream != nil {
		pipewireLibrary.symbols.stream_close(stream)
	}
}
