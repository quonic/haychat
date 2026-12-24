package picture_decoder

// The system's libwebp, loaded at run time before the lock-down, so that the decoder neither links
// it nor needs it for the other formats.

import "core:dynlib"
import "core:os"

WEBP_LIBRARY_ENV :: "HAYCHAT_WEBP_LIBRARY"
WEBP_LIBRARY_NAME :: "libwebp.so.7"

// Without the library WebP pictures are refused and the others still work.
loadWebP :: proc(webp: ^WebP) {
	_ = WebP_load(webp, os.get_env(WEBP_LIBRARY_ENV, context.allocator))
}

@(private = "file")
WEBP_SYMBOLS :: 2

// path is HAYCHAT_WEBP_LIBRARY or "". False leaves webp empty.
WebP_load :: proc(webp: ^WebP, path: string) -> bool {
	name := path != "" ? path : WEBP_LIBRARY_NAME
	count, ok := dynlib.initialize_symbols(webp, name, "WebP")
	if !ok || count != WEBP_SYMBOLS {
		webp^ = {}
		return false
	}
	return true
}
