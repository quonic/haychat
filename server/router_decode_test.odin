package server

import "../common"
import "core:encoding/cbor"
import "core:mem"
import "core:testing"

// The router and database tests share process-wide state (routerTestLock), and with several
// threads they wait for each other until they fail.
when ODIN_TEST {
	#assert(
		#config(ODIN_TEST_THREADS, 0) == 1,
		"run the server's tests with -define:ODIN_TEST_THREADS=1, as check.sh does",
	)
}

// The server's threads never free the temporary allocator, so what a decode puts there is lost
// for good. A ClientHello comes before anybody has signed in.
@(test)
testRouterDecodeLeavesNothingBehind :: proc(t: ^testing.T) {
	hello, helloErr := cbor.marshal(common.ClientHello{nickname = "alice"})
	defer delete(hello)
	history, historyErr := cbor.marshal(common.ClientFetchRoomHistoryPayload{roomId = 1})
	defer delete(history)
	assert(helloErr == nil && historyErr == nil, "expected both payloads encoded")

	temporary: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temporary, context.allocator)
	defer mem.tracking_allocator_destroy(&temporary)
	context.temp_allocator = mem.tracking_allocator(&temporary)

	decodedHello: common.ClientHello
	testing.expect(t, routerDecode(hello, &decodedHello), "expected the ClientHello read")
	delete(decodedHello.nickname)
	decodedHistory: common.ClientFetchRoomHistoryPayload
	testing.expect(t, routerDecode(history, &decodedHistory), "expected the request read")
	// A packet that ends in the middle.
	broken: common.ClientHello
	testing.expect(t, !routerDecode(hello[:len(hello) / 2], &broken), "expected it refused")
	delete(broken.nickname)
	testing.expect_value(t, temporary.total_memory_allocated, 0)
}
