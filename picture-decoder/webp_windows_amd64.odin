package picture_decoder

// On Windows libwebp is a part of the program: a library beside it would not load, because the
// lock-down allows only those signed by Microsoft. deploy/build-windows-webp.sh builds the half
// that decodes, and only a build with -define:HAYCHAT_PICTURE_WEBP=true links it. One without it
// refuses WebP pictures and shows the others.

@(private = "file")
LINKED :: #config(HAYCHAT_PICTURE_WEBP, false)

when LINKED {
	foreign import webpLibrary "system:haychat-webpdecoder.lib"

	@(private = "file")
	@(default_calling_convention = "c")
	foreign webpLibrary {
		WebPDecodeRGBAInto :: proc(
			data: [^]u8,
			size: uint,
			output: [^]u8,
			outputSize: uint,
			stride: i32,
		) -> [^]u8 ---
		WebPGetDecoderVersion :: proc() -> i32 ---
	}
}

loadWebP :: proc(webp: ^WebP) {
	when LINKED {
		webp.DecodeRGBAInto = WebPDecodeRGBAInto
		webp.GetDecoderVersion = WebPGetDecoderVersion
	}
}
