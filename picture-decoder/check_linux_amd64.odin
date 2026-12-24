package picture_decoder

// Mode.Check: before the first picture, the client asks whether a locked-down decoder really
// is locked down, and still decodes.

import "../client/picture"
import "base:intrinsics"
import "core:sys/linux"

// 8 x 8 pixels of CHECK_COLOUR in each format, made by dev/tools/picture-testdata.py.
@(private = "file", rodata)
CHECK_PICTURES := [?][]u8 {
	#load("testdata/check.png"),
	#load("testdata/check.jpg"),
	#load("testdata/check.gif"),
	#load("testdata/check.webp"),
}
@(private = "file")
CHECK_SIDE :: 8
@(private = "file")
CHECK_COLOUR :: [4]int{200, 90, 40, 255}
// JPEG and WebP change colours a little.
@(private = "file")
CHECK_TOLERANCE :: 8

checkSelf :: proc(webp: ^WebP) -> picture.CheckAnswer {
	answer := picture.CheckAnswer {
		magic = u32le(picture.MAGIC),
	}
	errors: [picture.Escape]linux.Errno
	_, errors[.OpenFile] = linux.open("/proc/self/status", {})
	_, errors[.OpenSocket] = linux.socket(.UNIX, .STREAM, {}, .HOPOPT)
	_, errors[.WriteToError] = linux.write(2, nil)
	_, errors[.ExecutableMemory] = mapMemory(4096, PROT_ALL, MAP_PRIVATE | MAP_ANONYMOUS)
	for err, attempt in errors {
		if err != .ENOSYS {
			answer.escapes += {attempt}
		}
	}
	for file in CHECK_PICTURES {
		decoded := decodeFile(webp, file, CHECK_SIDE, CHECK_SIDE)
		if decoded.result == .Shown && isCheckColour(decoded.pixels) {
			answer.decoded += {decoded.format}
		}
		delete(decoded.pixels)
	}
	return answer
}

PROT_ALL :: 0x7 // read, write, execute
MAP_PRIVATE :: 0x02
MAP_ANONYMOUS :: 0x20

// mmap(address, length, protection, flags, no file). Odin's own answers with a pointer only.
mapMemory :: proc(
	length, protection, flags: uintptr,
	address: uintptr = 0,
) -> (
	mapped: uintptr,
	err: linux.Errno,
) {
	result := int(
		intrinsics.syscall(linux.SYS_mmap, address, length, protection, flags, max(uintptr), 0),
	)
	if result < 0 {
		return 0, linux.Errno(-result)
	}
	return uintptr(result), .NONE
}

@(private = "file")
isCheckColour :: proc(pixels: [][4]u8) -> bool {
	for pixel in pixels {
		for wanted, channel in CHECK_COLOUR {
			if abs(int(pixel[channel]) - wanted) > CHECK_TOLERANCE {
				return false
			}
		}
	}
	return len(pixels) == CHECK_SIDE * CHECK_SIDE
}
