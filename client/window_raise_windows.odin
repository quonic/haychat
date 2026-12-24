#+build windows
package client

// Windows lets only the process the user last worked with move a window to the front. That is
// the second start (#168), or the one a browser made for a link, which hands the right to the
// window named by the instance file. A refusal is not an error: the window's taskbar button
// flashes then.

foreign import user32 "system:User32.lib"

@(default_calling_convention = "system")
foreign user32 {
	AllowSetForegroundWindow :: proc(dwProcessId: u32) -> b32 ---
}

@(private)
windowRaiseAllow :: proc(handoffDir: string) {
	pid, ok := readLinkInstancePID(handoffDir)
	if ok && linkProcessIsHayChat(pid) {
		_ = AllowSetForegroundWindow(u32(pid))
	}
}
