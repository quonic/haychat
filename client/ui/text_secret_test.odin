#+build linux
package ui

import "core:bytes"
import "core:crypto"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// A secret here is kept with this in every byte, so that looking for it does not find what it is
// compared with.
@(private = "file")
HIDDEN :: 0x5a

// How many times the secret is in what this process can write to: the heaps of Odin and of the C
// libraries, and the stacks.
@(private = "file")
countInMemory :: proc(hidden: []u8) -> (count: int) {
	CHUNK :: 1 << 20
	maps, mapsErr := os.read_entire_file("/proc/self/maps", context.temp_allocator)
	memory, memoryErr := os.open("/proc/self/mem")
	assert(mapsErr == nil && memoryErr == nil, "expected to read this process's memory")
	defer os.close(memory)
	chunk := make([]u8, CHUNK)
	defer delete(chunk)
	own := u64(uintptr(raw_data(chunk)))
	lines := string(maps)
	for line in strings.split_lines_iterator(&lines) {
		if !strings.contains(line, " rw") {
			continue
		}
		dash, space := strings.index_byte(line, '-'), strings.index_byte(line, ' ')
		from, _ := strconv.parse_u64_of_base(line[:dash], 16)
		to, _ := strconv.parse_u64_of_base(line[dash + 1:space], 16)
		for from < to {
			size, _ := os.read_at(memory, chunk[:min(CHUNK, int(to - from))], i64(from))
			if size < len(hidden) {
				break
			}
			for at := 0; at + len(hidden) <= size; at += 1 {
				next := bytes.index_byte(chunk[at:size], hidden[0] ~ HIDDEN)
				if next < 0 {
					break
				}
				at += next
				address := from + u64(at)
				if isHiddenAt(chunk[at:size], hidden) && (address < own || address >= own + CHUNK) {
					count += 1
				}
			}
			// The next piece begins so that none is missed between the two.
			from += size == CHUNK ? u64(size - len(hidden) + 1) : u64(size)
		}
		mem.zero_explicit(raw_data(chunk), CHUNK)
	}
	return
}

@(private = "file")
isHiddenAt :: proc(memory, hidden: []u8) -> bool {
	if len(memory) < len(hidden) {
		return false
	}
	for char, index in hidden {
		if memory[index] != char ~ HIDDEN {
			return false
		}
	}
	return true
}

// A passphrase that was on screen, on one line and on several, is in no cache and nowhere in the
// memory after the first frame without it: not here, and not in SDL3_ttf.
@(test)
testASecretIsGoneWithTheNextFrame :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	WORDS :: 5
	LETTERS :: 9
	hidden: [WORDS * (LETTERS + 1) - 1]u8
	crypto.rand_bytes(hidden[:])
	secret := make([]u8, len(hidden))
	defer delete(secret)
	for &char, index in hidden {
		char = (index + 1) % (LETTERS + 1) == 0 ? ' ' : 'a' + char % 26
		secret[index] = char
		char ~= HIDDEN
	}
	beginFrame(ctx)
	for width in ([?]f32{1000, 310, 110}) {
		height := wrappedTextHeight(ctx, string(secret), width, .Bold, .Secret)
		area := Rect{0, 0, width, height}
		wrappedLabel(ctx, area, string(secret), {255, 255, 255, 255}, .Bold, .Secret)
	}
	endFrame(ctx)
	testing.expect_value(t, len(ctx.texts), 3)
	testing.expect_value(t, len(ctx.lineTexts), 1 + 2 + WORDS)
	mem.zero_explicit(raw_data(secret), len(secret))
	testing.expect(t, countInMemory(hidden[:]) > 0, "expected it found while it is drawn")

	beginFrame(ctx)
	endFrame(ctx)
	testing.expect_value(t, len(ctx.texts), 0)
	testing.expect_value(t, len(ctx.lineTexts), 0)
	testing.expect_value(t, countInMemory(hidden[:]), 0)
	for word in 0 ..< WORDS {
		start := word * (LETTERS + 1)
		testing.expect_value(t, countInMemory(hidden[start:][:LETTERS]), 0)
	}
}
