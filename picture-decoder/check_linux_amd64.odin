package picture_decoder

import "../client/picture"
import "base:intrinsics"
import "core:sys/linux"

// What the filter did not refuse. Only its own error counts as refused: any other one says that
// the kernel looked at the call.
tryToEscape :: proc() -> (escapes: picture.Escapes) {
	errors: [picture.Escape]linux.Errno
	_, errors[.OpenFile] = linux.open("/proc/self/status", {})
	_, errors[.OpenSocket] = linux.socket(.UNIX, .STREAM, {}, .HOPOPT)
	_, errors[.WriteToError] = linux.write(2, nil)
	_, errors[.ExecutableMemory] = mapMemory(4096, PROT_ALL, MAP_PRIVATE | MAP_ANONYMOUS)
	for attempt in ([?]picture.Escape{.OpenFile, .OpenSocket, .WriteToError, .ExecutableMemory}) {
		if errors[attempt] != .ENOSYS {
			escapes += {attempt}
		}
	}
	return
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
