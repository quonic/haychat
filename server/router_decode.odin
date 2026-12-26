package server

import "core:encoding/cbor"

// Reads a request into value. The caller frees what the payload owns, also after a failure.
//
// core:encoding/cbor puts every field name and every [N]u8 it reads into the temporary allocator,
// and the server's threads never free that one, so with it each packet would leave something
// behind: a ClientHello 3.4 KB, from anybody who can reach the port
// (testRouterDecodeLeavesNothingBehind). Nothing else in the server calls cbor.unmarshal
// (dev/tools/repo-lint).
routerDecode :: proc(payload: []u8, value: ^$T) -> bool {
	return cbor.unmarshal(payload, value, temp_allocator = context.allocator) == nil
}
