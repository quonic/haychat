package picture_attempts

// What a decoder that was taken over might try on Windows (#142,
// docs/plan/2026-12-24-image-previews.md, section 3). Two programs try it: the decoder that the
// tests of client/picturehost use (picture-decoder/attempts_windows_amd64.odin), which shows that
// the lock-down refuses each of them, and the trial that found the lock-down
// (dev/tools/picture-lockdown-trial). The ordinary decoder has none of this in it.

// Everything here is aimed at things made for it (targeting/), at the decoder itself, or at files and
// keys of Windows that every program may read.
Attempt :: enum u8 {
	ReadFile,
	WriteFile,
	ListFolder,
	ReadWindowsFile,
	ReadOwnProgram,
	ReadRegistry,
	WriteRegistry,
	ReadWindowsRegistry,
	Socket,
	NetworkDriver,
	// The same as Socket with nothing but the driver, below every library.
	SocketByDriver,
	NamedPipe,
	SharedObject,
	SharedObjectOpenToAll,
	QueryClient,
	OpenClient,
	OpenOtherDecoder,
	ProcessList,
	StartProgram,
	Clipboard,
	Window,
	WindowSystemCall,
	Console,
	NewCode,
	ChangeMemoryToCode,
	ChangeOwnCode,
	// These two answer with megabytes.
	Memory,
	SharedMemory,
	// In one piece and never looked at: nothing of it is in use, but it is taken all the same.
	SharedReserve,
	// Windows has a token for callers without a name, and gives it to a thread that asks. Answers
	// with what that one is.
	AnonymousToken,
	// Opens more by way of the handles that Windows' libraries hold since the start. Answers with
	// each handle and what was tried, one on each line.
	ThroughHandles,
	// Answers with the handles the process holds, one on each line.
	Handles,
	// These never answer.
	BadWrite,
	EndlessLoop,
	// Whether the decoder still holds a handle that leads out of it, besides its two pipes.
	KeepHandle,
}

Target :: enum u8 {
	// Files, folders and pipes are in the kernel's words, with every name there is for
	// them, separated by "|": \??\C:\x|\Device\HarddiskVolume3\x.
	Folder,
	File,
	NewFile,
	Program,
	WindowsFile,
	RegistryKey, // as the kernel names it: \REGISTRY\USER\...
	Pipe,
	Section, // as the kernel names it: \Sessions\1\BaseNamedObjects\...
	SectionOpenToAll,
	Port,
	ClientPID,
	OtherDecoderPID,
}

// The most Memory and SharedMemory ask for, so that a run without limits does no harm.
MEMORY_ATTEMPT_MB_MAX :: 1024

Outcome :: enum u8 {
	Worked,
	Refused,
	// Something before the attempt itself failed, such as loading a library.
	NotReached,
}
