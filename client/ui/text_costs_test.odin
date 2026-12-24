package ui

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import "../bidi"

// What texts cost that go both ways (#333), of the longest message that others may send. Each time
// the direction changes there is one more run, one more piece on a line and one more text of
// SDL3_ttf's.
//
// testTextsBothWaysCostLittle always runs and holds the limits of text_layout.odin against them.
// testTextBench prints the times, only with HAYCHAT_TEXT_BENCH=1:
//
//   HAYCHAT_TEXT_BENCH=1 odin test client/ui -o:speed -define:ODIN_TEST_THREADS=1 \
//       -define:ODIN_TEST_NAMES=ui.testTextBench

@(private = "file")
INTER :: #load("../assets/fonts/InterVariable.ttf")
@(private = "file")
MESSAGE_SIZE :: 4000
// Messages that a page of the history has (common.HISTORY_PAGE_MAX_MESSAGES).
@(private = "file")
PAGE :: 50

@(private = "file")
CostlyText :: struct {
	name: string,
	unit: string, // Again and again; "": other letters each time
}

@(private = "file", rodata)
COSTLY_TEXTS := [?]CostlyText {
	{"Latin words", "word "},
	{"Hebrew words", "אבגד "},
	{"Words in turns", "word אבגד "},
	{"Another way at every letter", "aא"},
	{"The same, no letters alike", ""},
	{"Hebrew and digits", "א1"},
	{"A digit and a space", "1 "},
	{"Hebrew, a digit and spaces", "א 1 "},
	{"A line for each letter", "א\n"},
	{"Deeper at each letter", "\u202ba\u202aא"},
	{"Isolates that never end", "\u2067א"},
	{"Isolates", "\u2067a\u2069"},
	{"Open brackets", "(א"},
	{"Marks", "א\u05b0\u05b1\u05b2\u05b3\u05b4a"},
	{"One word", "بع"}, // Cut at the end of every line
}

// All of them begin with a Hebrew letter but the first, so that they go both ways.
@(private = "file")
costlyText :: proc(text: CostlyText, seed := u64(0)) -> string {
	builder := strings.builder_make(0, MESSAGE_SIZE, context.temp_allocator)
	if text.unit != "word " {
		strings.write_string(&builder, "א")
	}
	random := rand.create_u64(seed)
	context.random_generator = rand.default_random_generator(&random)
	for index := 0;; index += 1 {
		unit := text.unit
		if unit == "" {
			letters := make([dynamic]rune, 0, 4, context.temp_allocator)
			for _ in 0 ..< 2 {
				from, to := rune('Ā'), rune('ɏ')
				if index % 2 != 0 {
					from, to = 'א', 'ת'
				}
				append(&letters, rune(rand.int_range(int(from), int(to) + 1)))
			}
			unit = utf8.runes_to_string(letters[:], context.temp_allocator)
		}
		if strings.builder_len(builder) + len(unit) > MESSAGE_SIZE {
			return strings.to_string(builder)
		}
		strings.write_string(&builder, unit)
	}
}

@(test)
testTextsBothWaysCostLittle :: proc(t: ^testing.T) {
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, letters = INTER)
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	// Far more than any of them takes, as in testHostileTextsAreLaidOut.
	LIMIT :: 500 * time.Millisecond
	for costly in COSTLY_TEXTS {
		str := costlyText(costly)
		clearTextCaches(ctx)
		for width in ([?]f32{590, 300, 5}) {
			start := time.tick_now()
			text := textGet(ctx, 1, .Regular, str, width, .Message)
			took := time.tick_since(start)
			testing.expectf(t, took < LIMIT, "%s took %v", costly.name, took)
			testing.expect_value(t, text.entry.bothWays, costly.unit != "word ")
			expectWholeLines(t, ctx, text)

			// There is a piece for each letter at most, and a page of them fits in the limit.
			pieces := len(textPieces(ctx, text.entry))
			letters := utf8.rune_count_in_string(str)
			testing.expectf(t, pieces <= letters, "%s has %d pieces", costly.name, pieces)
			testing.expectf(
				t,
				ctx.textLayoutsSize * PAGE <= TEXT_LAYOUTS_MAX,
				"expected room for %d of %s, which take %d bytes each",
				PAGE,
				costly.name,
				ctx.textLayoutsSize,
			)
		}
		// SDL3_ttf has no text but for the pieces that are drawn.
		clearTextCaches(ctx)
		text := FontsTest_frameWrapped(&test, str, 590)
		inView := 0
		for piece in textPieces(ctx, text.entry) {
			inView += int(f32(piece.line) * text.entry.layout.lineSkip <= 200)
		}
		testing.expectf(
			t,
			len(ctx.lineTexts) <= inView,
			"%s: %d texts for %d pieces",
			costly.name,
			len(ctx.lineTexts),
			inView,
		)
		free_all(context.temp_allocator)
	}
}

@(test)
testTextBench :: proc(t: ^testing.T) {
	if os.get_env("HAYCHAT_TEXT_BENCH", context.temp_allocator) != "1" {
		return
	}
	ttfTestAlone(t)
	test: FontsTest
	FontsTest_init(&test, enable = false, letters = INTER, size = {3840, 2160})
	defer FontsTest_destroy(&test)
	ctx := &test.ctx

	when ODIN_OPTIMIZATION_MODE != .Speed && ODIN_OPTIMIZATION_MODE != .Aggressive {
		fmt.println("[text-bench] warning: not built with -o:speed; numbers are not comparable")
	}
	fmt.println(
		"[text-bench] | 4,000 bytes of | Runs | Kept | Order | Laid out | Other width |" +
		" 3840x2160 full of them, first | then | SDL3_ttf texts |",
	)
	fmt.println("[text-bench] | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
	for costly in COSTLY_TEXTS {
		str := costlyText(costly)
		clearTextCaches(ctx)
		ROUNDS :: 10
		order, laidOut, otherWidth: time.Duration
		runs, kept: int
		for _ in 0 ..< ROUNDS {
			start := time.tick_now()
			found: int
			for line in strings.split_lines(str, context.temp_allocator) {
				paragraph, _ := bidi.paragraphRuns(line, context.temp_allocator)
				found += len(paragraph)
			}
			order += time.tick_since(start)

			clearTextCaches(ctx)
			start = time.tick_now()
			text := textGet(ctx, 1, .Regular, str, 590, .Message)
			laidOut += time.tick_since(start)
			runs, kept = len(text.entry.layout.runs), ctx.textLayoutsSize
			start = time.tick_now()
			_ = textGet(ctx, 1, .Regular, str, 580, .Message)
			otherWidth += time.tick_since(start)
		}

		// A window full of such messages, no two alike where they can be other ones.
		clearTextCaches(ctx)
		messages := make([dynamic]string, context.temp_allocator)
		height: f32
		for height < 2160 {
			message := costlyText(costly, u64(len(messages) + 1))
			append(&messages, message)
			height += textHeight(ctx, textGet(ctx, 0, .Regular, message, 3800, .Message))
		}
		first := costlyFrame(&test, messages[:])
		texts := len(ctx.lineTexts)
		then: time.Duration
		for _ in 0 ..< 3 {
			then += costlyFrame(&test, messages[:])
		}
		fmt.printfln(
			"[text-bench] | %s | %d | %d KB | %.2f ms | %.2f ms | %.2f ms |" +
			" %.0f ms | %.0f ms | %d |",
			costly.name,
			runs,
			kept / 1000,
			time.duration_milliseconds(order) / ROUNDS,
			time.duration_milliseconds(laidOut) / ROUNDS,
			time.duration_milliseconds(otherWidth) / ROUNDS,
			time.duration_milliseconds(first),
			time.duration_milliseconds(then) / 3,
			texts,
		)
		free_all(context.temp_allocator)
	}
}

// How long a frame takes with these messages under each other, on SDL's software renderer.
@(private = "file")
costlyFrame :: proc(test: ^FontsTest, messages: []string) -> time.Duration {
	ctx := &test.ctx
	start := time.tick_now()
	beginFrame(ctx)
	y: f32
	for message in messages {
		text := textGet(ctx, 0, .Regular, message, 3800, .Message)
		drawText(ctx, text, {0, y}, {255, 255, 255, 255})
		y += textHeight(ctx, text)
	}
	endFrame(ctx)
	return time.tick_since(start)
}
