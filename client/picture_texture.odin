package client

import "core:c"
import SDL "vendor:sdl3"

// The window's side of decoded pictures (#142, picture_show.odin): a texture for each. The
// transcript draws them (client/ui/transcript_picture.odin). UI thread only, between frames.

pictureTextures :: proc(renderer: ^SDL.Renderer) -> PictureSurfaces {
	return {data = renderer, create = pictureTextureCreate, destroy = pictureTextureDestroy}
}

@(private = "file")
pictureTextureCreate :: proc(data: rawptr, pixels: []u8, width, height: int) -> rawptr {
	texture := SDL.CreateTexture(
		(^SDL.Renderer)(data),
		.RGBA32,
		.STATIC,
		c.int(width),
		c.int(height),
	)
	if texture == nil {
		return nil
	}
	if !SDL.UpdateTexture(texture, nil, raw_data(pixels), c.int(width * 4)) {
		SDL.DestroyTexture(texture)
		return nil
	}
	_ = SDL.SetTextureBlendMode(texture, {.BLEND})
	// A narrow window draws it smaller than it was decoded for.
	_ = SDL.SetTextureScaleMode(texture, .LINEAR)
	return texture
}

@(private = "file")
pictureTextureDestroy :: proc(data: rawptr, handle: rawptr) {
	SDL.DestroyTexture((^SDL.Texture)(handle))
}
