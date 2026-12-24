#+build !linux
#+build !windows
package systemfont

// No fonts of the system on this platform.
systemFinder :: proc() -> Finder {
	return listFinder("", nil)
}
