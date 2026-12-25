#+private
package motion

import "core:sys/windows"

// Settings → Accessibility → Visual effects → Animation effects.
SPI_GETCLIENTAREAANIMATION :: 0x1042

desktopReducesMotion :: proc(reader: ^Reader) -> bool {
	animated: windows.BOOL = true
	if !windows.SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &animated, 0) {
		return false
	}
	return !bool(animated)
}
