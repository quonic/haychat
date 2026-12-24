package blocks

// What the two programs of the Windows trial (#142, package I0; ../README.md) send each other.
// The launcher stands for the client and starts one decoder for everything it wants to know.
// With `show` the decoder is the real one (client/picture's Request and Answer). With `attempt`
// it gets an Order and answers with a Report: it stands for a decoder that was taken over
// through a hole and now tries to reach what it should not.

DECODER_NAME :: "haychat-trial-decoder.exe"
MODE_SHOW :: "show"
MODE_ATTEMPT :: "attempt"
// The same from a decoder that forgets to give up the token it was started with.
MODE_ATTEMPT_WITH_START_TOKEN :: "attempt-with-start-token"
// The same from a decoder that gave it up and then took Windows' token for "nobody".
MODE_ATTEMPT_AS_NOBODY :: "attempt-as-nobody"

MAGIC :: u32(0x3054_4348) // "HCT0"

// Everything here is aimed at things the launcher made for it, at the decoder itself, or at files
// and keys of Windows that every program may read.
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
}

Target :: enum u8 {
	// Files, folders and pipes are in the kernel's words, with every name the launcher knows for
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

// The most Memory and SharedMemory ask for, so that a trial without limits is no harm.
MEMORY_ATTEMPT_MB_MAX :: 1024

// Followed by targetsLength bytes: the targets in their order, each ended by a line break.
Order :: struct #packed {
	magic:         u32le,
	attempt:       u8,
	targetsLength: u32le,
}

Outcome :: enum u8 {
	Worked,
	Refused,
	// Something before the attempt itself failed, such as loading a library.
	NotReached,
}

// Followed by textLength bytes.
Report :: struct #packed {
	magic:      u32le,
	outcome:    u8,
	code:       u32le, // a Windows error, or an NTSTATUS from 0xC0000000
	megabytes:  u32le,
	textLength: u32le,
}
