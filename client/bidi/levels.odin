package bidi

import "core:slice"

// The rules of UAX #9 that give each character of a paragraph its level.

@(private)
Text :: struct {
	chars:   []rune, // nil: no character is a bracket
	classes: []Class,
	levels:  []u8, // Set by resolveLevels
	base:    u8, // The paragraph's own level, set by resolveLevels
}

// Of an initiator or a PDI that has no other one.
@(private = "file")
NO_MATCH :: -1

// P2 to I2, without L1. base is the paragraph's level, negative: by its first letter. The layout
// ends a paragraph only at a line break, so a text may have other characters of the class B, such
// as U+2029, in the middle: they end every embedding and isolate, and base is for all of the text.
// Everything it makes is from the temporary allocator.
@(private)
resolveLevels :: proc(text: ^Text, base := -1) {
	context.allocator = context.temp_allocator
	count := len(text.classes)
	text.levels = make([]u8, count)

	matches, goesLeft, baseGoesLeft := matchIsolates(text.classes)
	text.base = base < 0 ? u8(baseGoesLeft) : u8(base)
	classes := resolveExplicit(text, matches, goesLeft)

	// From here on, what X9 takes out is not there.
	kept := make([dynamic]i32, 0, count)
	for class, index in text.classes {
		if class not_in REMOVED {
			append(&kept, i32(index))
		}
	}

	// BD7: the level runs
	LevelRun :: struct {
		start, end: i32, // Of kept
		level:      u8, // The rules below raise those of its characters
	}
	runs := make([dynamic]LevelRun)
	runAt := make([]i32, count) // Only of the first character of each run
	for index, at in kept {
		if at == 0 || text.levels[index] != runs[len(runs) - 1].level {
			runAt[index] = i32(len(runs))
			append(&runs, LevelRun{i32(at), i32(at), text.levels[index]})
		}
		runs[len(runs) - 1].end += 1
	}

	// X10: an isolate's text is one thing for the text around it. So the run that ends with an
	// initiator goes on with the one that begins with its PDI, and the rules look at these
	// sequences (BD13). All between the two has a higher level, or both are in one run, so the PDI
	// of an initiator that ends a run always begins a later one.
	sequence := make([dynamic]i32, 0, len(kept))
	inSequences := 0
	for run, number in runs {
		first := kept[run.start]
		if text.classes[first] == .PDI && matches[first] != NO_MATCH {
			continue // Belongs to an earlier one
		}
		clear(&sequence)
		last := number
		isOpen := false
		// No sequence is longer than all that is kept. If matches ever went round in a circle, this
		// would end nevertheless, and only the order would be wrong.
		for len(sequence) < len(kept) {
			append(&sequence, ..kept[runs[last].start:runs[last].end])
			end := kept[runs[last].end - 1]
			if text.classes[end] not_in ISOLATES {
				break
			}
			if matches[end] == NO_MATCH {
				isOpen = true
				break
			}
			last = int(runAt[matches[end]])
		}
		inSequences += len(sequence)
		before, after := text.base, text.base
		if number > 0 {
			before = runs[number - 1].level
		}
		if last + 1 < len(runs) && !isOpen {
			after = runs[last + 1].level
		}
		start := directionOf(max(run.level, before))
		end := directionOf(max(run.level, after))
		resolveWeak(classes, sequence[:], start)
		resolveBrackets(text^, classes, sequence[:], run.level, start)
		resolveNeutral(classes, sequence[:], run.level, start, end)
		raiseLevels(text.levels, classes, sequence[:], run.level)
	}
	when ODIN_TEST {
		assert(inSequences == len(kept), "expected each character in one sequence")
	}

	level := text.base
	for class, index in text.classes {
		if class in REMOVED {
			text.levels[index] = level
		}
		level = text.levels[index]
	}
}

// L1: tabs, line breaks and the spaces before them or at the end have the level of the paragraph.
// levels and classes are those of a line.
@(private)
resetLevels :: proc(levels: []u8, classes: []Class, base: u8) {
	resets := true
	#reverse for &level, index in levels {
		class := classes[index]
		switch {
		case class == .B || class == .S:
			resets = true
		case class == .WS || class == .PDI || class in ISOLATES || class in REMOVED:
		case:
			resets = false
		}
		if resets {
			level = base
		}
	}
}

@(private = "file")
directionOf :: proc(level: u8) -> Class {
	return level & 1 != 0 ? .R : .L
}

// BD9: which PDI ends which isolate, both ways. P2 and P3 for each isolate and for the paragraph:
// whether the first letter in it, but not in an isolate in it, reads from right to left.
@(private = "file")
matchIsolates :: proc(
	classes: []Class,
) -> (
	matches: []i32,
	goesLeft: []bool, // Of an initiator
	baseGoesLeft: bool,
) {
	matches = make([]i32, len(classes))
	slice.fill(matches, NO_MATCH)
	goesLeft = make([]bool, len(classes))
	Isolate :: struct {
		at:        i32,
		hasLetter: bool,
	}
	open := make([dynamic]Isolate)
	baseHasLetter: bool
	for class, index in classes {
		#partial switch class {
		case .L, .R, .AL:
			if last := len(open) - 1; last < 0 {
				if !baseHasLetter {
					baseHasLetter, baseGoesLeft = true, class != .L
				}
			} else if !open[last].hasLetter {
				open[last].hasLetter = true
				goesLeft[open[last].at] = class != .L
			}
		case .LRI, .RLI, .FSI:
			append(&open, Isolate{at = i32(index)})
		case .PDI:
			if len(open) > 0 {
				initiator := pop(&open).at
				matches[initiator] = i32(index)
				matches[index] = initiator
			}
		case .B:
			clear(&open)
		}
	}
	return
}

// X1 to X8: the levels that the steering characters give, and the classes, which an override
// changes.
@(private = "file")
resolveExplicit :: proc(text: ^Text, matches: []i32, goesLeft: []bool) -> (classes: []Class) {
	classes = make([]Class, len(text.classes))
	Status :: struct {
		level:     u8,
		override:  Class, // ON: none
		isIsolate: bool,
	}
	stack: [DEPTH_MAX + 2]Status
	stack[0] = {text.base, .ON, false}
	top, validIsolates := 0, 0
	overIsolates, overEmbeddings := 0, 0 // Those too deep for a level
	for class, index in text.classes {
		classes[index] = class
		#partial switch class {
		case .RLE, .LRE, .RLO, .LRO, .RLI, .LRI, .FSI:
			status := stack[top]
			text.levels[index] = status.level
			isIsolate := class in ISOLATES
			if isIsolate && status.override != .ON {
				classes[index] = status.override
			}
			left := class == .RLE || class == .RLO || class == .RLI
			if class == .FSI {
				left = goesLeft[index]
			}
			level := left ? (status.level + 1) | 1 : (status.level + 2) & ~u8(1)
			if level <= DEPTH_MAX && overIsolates == 0 && overEmbeddings == 0 {
				override := Class.ON
				#partial switch class {
				case .RLO:
					override = .R
				case .LRO:
					override = .L
				}
				top += 1
				stack[top] = {level, override, isIsolate}
				validIsolates += int(isIsolate)
			} else if isIsolate {
				overIsolates += 1
			} else if overIsolates == 0 {
				overEmbeddings += 1
			}
		case .PDI:
			if overIsolates > 0 {
				overIsolates -= 1
			} else if validIsolates > 0 {
				// With the isolate end the embeddings in it that nobody ended.
				overEmbeddings = 0
				for !stack[top].isIsolate {
					top -= 1
				}
				top -= 1
				validIsolates -= 1
			}
			text.levels[index] = stack[top].level
			if stack[top].override != .ON {
				classes[index] = stack[top].override
			}
		case .PDF:
			if overIsolates > 0 {
				// It ends nothing outside of the isolate it is in.
			} else if overEmbeddings > 0 {
				overEmbeddings -= 1
			} else if !stack[top].isIsolate && top > 0 {
				top -= 1
			}
		case .B:
			// X8: with the paragraph end its embeddings and isolates.
			top, validIsolates, overIsolates, overEmbeddings = 0, 0, 0, 0
			text.levels[index] = text.base
		case .BN:
		case:
			text.levels[index] = stack[top].level
			if stack[top].override != .ON {
				classes[index] = stack[top].override
			}
		}
	}
	return
}

// W1 to W7: marks, digits and what stands between and beside digits. start is the direction of the
// text before the sequence (sos).
@(private = "file")
resolveWeak :: proc(classes: []Class, sequence: []i32, start: Class) {
	// W1. Behind an isolate a mark is neutral, as the characters of the isolate are.
	before := start
	for index in sequence {
		if classes[index] == .NSM {
			classes[index] = before
		}
		before = classes[index]
	}
	// W2 and W3
	letter := start
	for index in sequence {
		#partial switch classes[index] {
		case .L, .R:
			letter = classes[index]
		case .AL:
			letter = .AL
			classes[index] = .R
		case .EN:
			if letter == .AL {
				classes[index] = .AN
			}
		}
	}
	// W4: one separator between two digits of a kind
	for index, at in sequence {
		class := classes[index]
		if (class != .ES && class != .CS) || at == 0 || at + 1 == len(sequence) {
			continue
		}
		digit := classes[sequence[at - 1]]
		if digit == classes[sequence[at + 1]] && (digit == .EN || digit == .AN && class == .CS) {
			classes[index] = digit
		}
	}
	// W5 and W6: signs such as % beside a digit are of the number, and what is left is neutral.
	for at := 0; at < len(sequence); {
		class := classes[sequence[at]]
		if class != .ET {
			if class == .ES || class == .CS {
				classes[sequence[at]] = .ON
			}
			at += 1
			continue
		}
		end := at
		for end < len(sequence) && classes[sequence[end]] == .ET {
			end += 1
		}
		beside :=
			at > 0 && classes[sequence[at - 1]] == .EN ||
			end < len(sequence) && classes[sequence[end]] == .EN
		for index in sequence[at:end] {
			classes[index] = beside ? .EN : .ON
		}
		at = end
	}
	// W7
	letter = start
	for index in sequence {
		#partial switch classes[index] {
		case .L, .R:
			letter = classes[index]
		case .EN:
			if letter == .L {
				classes[index] = .L
			}
		}
	}
}

// The direction that a class counts as for neutral characters: digits read from left to right, but
// stand in the text as something from right to left.
@(private = "file")
strongOf :: proc(class: Class) -> (direction: Class, ok: bool) {
	#partial switch class {
	case .L:
		return .L, true
	case .R, .EN, .AN:
		return .R, true
	}
	return
}

// N0: the two brackets of a pair go in one direction, that of the text around them if there is any
// of it between them.
@(private = "file")
resolveBrackets :: proc(
	text: Text,
	classes: []Class,
	sequence: []i32,
	level: u8,
	start: Class,
) {
	if text.chars == nil {
		return
	}
	// BD16. Both of a pair are places in sequence.
	Pair :: struct {
		open, close: i32,
	}
	pairs := make([dynamic]Pair)
	stack: [BRACKETS_MAX]struct {
		closing: rune,
		at:      i32,
	}
	depth := 0
	scan: for index, at in sequence {
		if classes[index] != .ON {
			continue
		}
		bracket := bracketOf(text.chars[index]) or_continue
		if bracket.opens {
			if depth == BRACKETS_MAX {
				break scan
			}
			stack[depth] = {bracket.closing, i32(at)}
			depth += 1
			continue
		}
		#reverse for entry, place in stack[:depth] {
			if entry.closing == bracket.closing {
				append(&pairs, Pair{entry.at, i32(at)})
				depth = place // Those opened after it stay without a pair.
				break
			}
		}
	}
	slice.sort_by(pairs[:], proc(a, b: Pair) -> bool {return a.open < b.open})

	own := directionOf(level)
	before, seen := start, i32(0) // The direction of what is before the pair, up to seen
	for pair in pairs {
		hasOwn, hasOther: bool
		for index in sequence[pair.open + 1:pair.close] {
			direction := strongOf(classes[index]) or_continue
			if direction == own {
				hasOwn = true
				break
			}
			hasOther = true
		}
		for index in sequence[seen:pair.open] {
			before = strongOf(classes[index]) or_continue
		}
		seen = pair.open
		if !hasOwn && !hasOther {
			continue
		}
		direction := hasOwn ? own : before
		for at in ([2]i32{pair.open, pair.close}) {
			classes[sequence[at]] = direction
			// The marks on a bracket go with it.
			for index in sequence[at + 1:] {
				if text.classes[index] != .NSM {
					break
				}
				classes[index] = direction
			}
		}
	}
}

// N1 and N2: neutral characters between two texts of one direction go with them, others with the
// text they are in. end is the direction of the text after the sequence (eos).
@(private = "file")
resolveNeutral :: proc(classes: []Class, sequence: []i32, level: u8, start, end: Class) {
	before := start
	for at := 0; at < len(sequence); {
		if classes[sequence[at]] not_in NEUTRALS {
			before = strongOf(classes[sequence[at]]) or_else before
			at += 1
			continue
		}
		stop := at
		for stop < len(sequence) && (classes[sequence[stop]] in NEUTRALS) {
			stop += 1
		}
		after := end
		if stop < len(sequence) {
			after = strongOf(classes[sequence[stop]]) or_else end
		}
		for index in sequence[at:stop] {
			classes[index] = before == after ? before : directionOf(level)
		}
		at = stop
	}
}

// I1 and I2
@(private = "file")
raiseLevels :: proc(levels: []u8, classes: []Class, sequence: []i32, level: u8) {
	isOdd := level & 1 != 0
	for index in sequence {
		#partial switch classes[index] {
		case .L:
			levels[index] = isOdd ? level + 1 : level
		case .R:
			levels[index] = isOdd ? level : level + 1
		case .AN, .EN:
			levels[index] = isOdd ? level + 1 : level + 2
		}
	}
}
