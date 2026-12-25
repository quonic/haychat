package blocks

// What the two programs of the Windows trial (#142, package I0; ../README.md) send each other.
// The launcher stands for the client and starts one decoder for everything it wants to know.
// With `show` the decoder is the real one (client/picture's Request and Answer). With `attempt`
// it gets an Order and answers with a Report: it stands for a decoder that was taken over
// through a hole and now tries to reach what it should not (picture-decoder/attempts).

DECODER_NAME :: "haychat-trial-decoder.exe"
MODE_SHOW :: "show"
MODE_ATTEMPT :: "attempt"
// The same from a decoder that forgets to give up the token it was started with.
MODE_ATTEMPT_WITH_START_TOKEN :: "attempt-with-start-token"
// The same from a decoder that gave it up and then took Windows' token for "nobody".
MODE_ATTEMPT_AS_NOBODY :: "attempt-as-nobody"

MAGIC :: u32(0x3054_4348) // "HCT0"

// Followed by targetsLength bytes: the targets in their order, each ended by a line break.
Order :: struct #packed {
	magic:         u32le,
	attempt:       u8, // attempts.Attempt
	targetsLength: u32le,
}

// Followed by textLength bytes.
Report :: struct #packed {
	magic:      u32le,
	outcome:    u8, // attempts.Outcome
	code:       u32le, // a Windows error, or an NTSTATUS from 0xC0000000
	megabytes:  u32le,
	textLength: u32le,
}
