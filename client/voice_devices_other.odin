#+build !windows
package client

// Only Windows has a privacy setting that SDL reports as an error.
voiceErrorIsAccessDenied :: proc(problem: string) -> bool {
	return false
}
