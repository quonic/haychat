package systemfont

// Fonts of the system for the characters that the client's own fonts do not have (#309): Chinese,
// Japanese, Korean, Hebrew, Arabic, Thai and so on. A Loader finds and opens them on a thread of
// its own, started with the first character asked for, because the first look at the system's
// fonts takes seconds where fontconfig has no cache of them yet. What asks, how many fonts stay
// open and what they are drawn with is the UI's (client/ui/system_fonts.odin).
//
// Where the fonts are found is a Finder's: fontconfig on Linux (finder_linux.odin), a fixed list
// on Windows (finder_list.odin). Like client/opus, this package has no HayChat types.

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

REQUEST_CHARS_MAX :: 64
// Also the most fonts that one request makes the client open.
ANSWER_FONTS_MAX :: 16

// Characters that no open font has.
Request :: struct {
	chars: [dynamic; REQUEST_CHARS_MAX]rune,
	size:  f32,
	bold:  bool,
}

// The one who takes it closes the fonts (closeFont). A character of the request that no font here
// has and that is not in nowhere was not looked for, because the answer was full.
Answer :: struct {
	request: Request,
	fonts:   [dynamic; ANSWER_FONTS_MAX]^ttf.Font,
	nowhere: [dynamic; REQUEST_CHARS_MAX]rune,
}

// Which fonts to prefer for a character that several languages write in their own way.
Language :: enum {
	Any,
	ChineseSimplified,
	ChineseTraditional,
	Japanese,
	Korean,
}

FontFile :: struct {
	path: string, // In the temp allocator
	face: i64, // As FreeType counts: the named instance of a variable font in the upper 16 bits
}

// find is called on the Loader's thread, destroy once that has ended.
Finder :: struct {
	data:    rawptr,
	find:    proc(
		data: rawptr,
		char: rune,
		language: Language,
		bold: bool,
	) -> (
		file: FontFile,
		ok: bool,
	),
	destroy: proc(data: rawptr),
}

Loader :: struct {
	finder:   Finder,
	language: Language, // The user's own, for Chinese characters
	wake:     proc(data: rawptr), // Called on the loader's thread when an answer is there
	wakeData: rawptr,
	thread:   ^thread.Thread,
	waiting:  bool, // For an answer; only the asker's thread reads it
	mutex:    sync.Mutex, // For what follows
	changed:  sync.Cond,
	request:  Maybe(Request),
	answer:   Maybe(Answer),
	stopping: bool,
}

// Whoever opens or closes a font while a Loader runs holds it: FreeType wants one lock around
// both, and SDL3_ttf's own covers only the opening. A thread that draws with its fonts needs none.
openCloseMutex: sync.Mutex

closeFont :: proc(font: ^ttf.Font) {
	if font != nil {
		sync.guard(&openCloseMutex)
		ttf.CloseFont(font)
	}
}

@(private)
openFont :: proc(file: FontFile, size: f32) -> ^ttf.Font {
	properties := SDL.CreateProperties()
	defer SDL.DestroyProperties(properties)
	path := strings.clone_to_cstring(file.path, context.temp_allocator)
	_ = SDL.SetStringProperty(properties, ttf.PROP_FONT_CREATE_FILENAME_STRING, path)
	_ = SDL.SetNumberProperty(properties, ttf.PROP_FONT_CREATE_FACE_NUMBER, file.face)
	_ = SDL.SetFloatProperty(properties, ttf.PROP_FONT_CREATE_SIZE_FLOAT, size)
	sync.guard(&openCloseMutex)
	font := ttf.OpenFontWithProperties(properties)
	if font != nil {
		// Not for the looks: with it FreeType tells the width of a character without loading it, if
		// the font is no variable one. HarfBuzz remembers only 256 widths of a font, and SDL3_ttf
		// asks for all of them again for every line: a long Chinese message took 0.3 s to lay out.
		ttf.SetFontHinting(font, .LIGHT)
	}
	return font
}

// Asks for fonts, unless an answer is still to come. False also where no thread could be started.
Loader_ask :: proc(loader: ^Loader, request: Request) -> bool {
	if loader.waiting {
		return false
	}
	if loader.thread == nil {
		loader.thread = thread.create_and_start_with_data(loader, loaderRun, context)
		if loader.thread == nil {
			return false
		}
	}
	loader.waiting = true
	sync.guard(&loader.mutex)
	loader.request = request
	sync.cond_signal(&loader.changed)
	return true
}

// The answer to the last request, once.
Loader_take :: proc(loader: ^Loader) -> (answer: Answer, ok: bool) {
	if !loader.waiting {
		return {}, false
	}
	sync.guard(&loader.mutex)
	answer, ok = loader.answer.?
	if ok {
		loader.answer = nil
		loader.waiting = false
	}
	return
}

// Waits for the thread, which may still be looking at the system's fonts for the first time.
Loader_stop :: proc(loader: ^Loader) {
	if loader.thread != nil {
		sync.lock(&loader.mutex)
		loader.stopping = true
		sync.cond_signal(&loader.changed)
		sync.unlock(&loader.mutex)
		thread.join(loader.thread)
		thread.destroy(loader.thread)
	}
	if answer, ok := Loader_take(loader); ok {
		for font in answer.fonts {
			closeFont(font)
		}
	}
	if loader.finder.destroy != nil {
		loader.finder.destroy(loader.finder.data)
	}
	loader^ = {}
}

@(private = "file")
loaderRun :: proc(data: rawptr) {
	loader := (^Loader)(data)
	// A thread started with an explicit context leaves its temp allocator to us.
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(
			(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
		)
	}
	for {
		request, ok := loaderNext(loader)
		if !ok {
			return
		}
		answer := loaderAnswer(loader, request)
		sync.lock(&loader.mutex)
		loader.answer = answer
		sync.unlock(&loader.mutex)
		if loader.wake != nil {
			loader.wake(loader.wakeData)
		}
	}
}

@(private = "file")
loaderNext :: proc(loader: ^Loader) -> (request: Request, ok: bool) {
	sync.guard(&loader.mutex)
	for loader.request == nil && !loader.stopping {
		sync.cond_wait(&loader.changed, &loader.mutex)
	}
	if loader.stopping {
		return {}, false
	}
	request = loader.request.?
	loader.request = nil
	return request, true
}

@(private = "file")
loaderStopping :: proc(loader: ^Loader) -> bool {
	sync.guard(&loader.mutex)
	return loader.stopping
}

@(private = "file")
loaderAnswer :: proc(loader: ^Loader, request: Request) -> Answer {
	request := request
	answer := Answer {
		request = request,
	}
	han := loader.language
	for char in request.chars {
		if languageOf(char, .Any) == .Japanese {
			han = .Japanese // Kana: the Chinese characters beside it are Japanese ones.
		}
	}
	search: for char in request.chars {
		if len(answer.fonts) == cap(answer.fonts) || loaderStopping(loader) {
			break
		}
		for font in answer.fonts {
			if ttf.FontHasGlyph(font, u32(char)) {
				continue search
			}
		}
		defer free_all(context.temp_allocator)
		language := languageOf(char, han)
		file, found := loader.finder.find(loader.finder.data, char, language, request.bold)
		font: ^ttf.Font
		if found {
			font = openFont(file, request.size)
		}
		if font != nil && !ttf.FontHasGlyph(font, u32(char)) {
			closeFont(font)
			font = nil
		}
		if font != nil {
			append(&answer.fonts, font)
		} else {
			append(&answer.nowhere, char)
		}
	}
	return answer
}
