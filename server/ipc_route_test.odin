package server

import "../common"
import "core:testing"

// ipcRouteTestEndpoint registers a service endpoint the way each service process does at
// startup.
ipcRouteTestEndpoint :: proc(service: IPC_Endpoint) -> IPC_Endpoint {
	ctx := IPC_Server_Context{}
	serverErr := IPC_Server_init(&ctx, service)
	assert(serverErr == nil, "expected IPC server init to succeed")
	endpoint, clientErr := IPC_Client_init(&ctx)
	assert(clientErr == nil, "expected IPC client init to succeed")
	return endpoint
}

ipcRouteTestQueueIsEmpty :: proc(endpoint: IPC_Endpoint) -> bool {
	msg, err := IPC_Client_poll(endpoint)
	if err == nil {
		IPC__message_deinit(&msg)
		return false
	}
	return true
}

@(test)
testIPCClientSendFromMainRoutesEachMessageToItsService :: proc(t: ^testing.T) {
	routerTestLock(t)

	mainEndpoint := IPC_Main_init()
	networkEndpoint := ipcRouteTestEndpoint(.Network)
	databaseEndpoint := ipcRouteTestEndpoint(.Database)

	assert(
		IPC_Client_send(mainEndpoint, NetworkDisconnectPeer{peerId = 7}) == nil,
		"expected Main to route NetworkDisconnectPeer, got an error",
	)
	assert(
		IPC_Client_send(
			mainEndpoint,
			DatabaseQuery {
				request_id = 11,
				request = common.DatabaseRoomListRequest{userId = 5},
			},
		) ==
		nil,
		"expected Main to route DatabaseQuery, got an error",
	)

	networkMsg, networkErr := IPC_Client_poll(networkEndpoint)
	assert(networkErr == nil, "expected the network queue to hold the disconnect")
	disconnect, isDisconnect := networkMsg.(NetworkDisconnectPeer)
	assert(
		isDisconnect && disconnect.peerId == 7,
		"expected NetworkDisconnectPeer{peerId = 7} on the network queue",
	)
	IPC__message_deinit(&networkMsg)

	databaseMsg, databaseErr := IPC_Client_poll(databaseEndpoint)
	assert(databaseErr == nil, "expected the database queue to hold the query")
	query, isQuery := databaseMsg.(DatabaseQuery)
	assert(isQuery && query.request_id == 11, "expected DatabaseQuery 11 on the database queue")
	IPC__message_deinit(&databaseMsg)

	// Every message went to exactly one queue.
	assert(ipcRouteTestQueueIsEmpty(networkEndpoint), "expected the network queue to be empty")
	assert(ipcRouteTestQueueIsEmpty(databaseEndpoint), "expected the database queue to be empty")
	assert(ipcRouteTestQueueIsEmpty(mainEndpoint), "expected the main queue to be empty")
}

@(test)
testIPCClientSendFromMainRefusesMessagesWithoutARoute :: proc(t: ^testing.T) {
	routerTestLock(t)

	mainEndpoint := IPC_Main_init()
	networkEndpoint := ipcRouteTestEndpoint(.Network)

	// Shutdown and restart are addressed to one service at a time with IPC_Server_send, and
	// inbound kinds such as NetworkPeerDisconnected have no destination when Main sends them.
	assert(
		IPC_Client_send(mainEndpoint, ProcessShutdown{}) != nil,
		"expected Main's ProcessShutdown to have no route",
	)
	assert(
		IPC_Client_send(mainEndpoint, NetworkPeerDisconnected{peerId = 2}) != nil,
		"expected Main's NetworkPeerDisconnected to have no route",
	)
	assert(ipcRouteTestQueueIsEmpty(networkEndpoint), "expected nothing queued for the network")
	assert(ipcRouteTestQueueIsEmpty(mainEndpoint), "expected nothing queued for main")
}

@(test)
testIPCClientSendFromAServiceRoutesToMain :: proc(t: ^testing.T) {
	routerTestLock(t)

	mainEndpoint := IPC_Main_init()
	databaseEndpoint := ipcRouteTestEndpoint(.Database)

	assert(
		IPC_Client_send(databaseEndpoint, DatabaseStartupReady{}) == nil,
		"expected the database endpoint to route to Main",
	)
	msg, err := IPC_Client_poll(mainEndpoint)
	assert(err == nil, "expected the main queue to hold the startup message")
	_, isReady := msg.(DatabaseStartupReady)
	assert(isReady, "expected DatabaseStartupReady on the main queue")
	IPC__message_deinit(&msg)
}

// A worker that has not registered yet has the zero endpoint in the configuration.
@(test)
testIPCUnknownEndpointReachesNobody :: proc(t: ^testing.T) {
	routerTestLock(t)

	mainEndpoint := IPC_Main_init()
	networkEndpoint := ipcRouteTestEndpoint(.Network)
	databaseEndpoint := ipcRouteTestEndpoint(.Database)
	storageEndpoint := ipcRouteTestEndpoint(.Storage)
	unregistered: IPC_Endpoint

	mainContext := IPC_Server_Context{}
	IPC_Server_send(&mainContext, unregistered, Wake{})
	assert(
		IPC_Client_send(unregistered, DatabaseStartupReady{}) != nil,
		"expected a send from an unregistered endpoint to be refused",
	)
	assert(!IPC_Client_wait(unregistered, 0), "expected nothing to wait for")
	for endpoint in ([]IPC_Endpoint {
			unregistered,
			mainEndpoint,
			networkEndpoint,
			databaseEndpoint,
			storageEndpoint,
		}) {
		assert(ipcRouteTestQueueIsEmpty(endpoint), "expected the message on no queue")
	}
}

@(test)
testIPCWithoutStateRefusesMessages :: proc(t: ^testing.T) {
	routerTestLock(t)

	routerResetIPCState()
	assert(
		IPC_Client_send(.Network, NetworkPeerDisconnected{}) != nil,
		"expected a send without IPC state to be refused",
	)
	_, err := IPC_Client_poll(.Main)
	assert(err != nil, "expected nothing to poll without IPC state")
	assert(!IPC_Client_wait(.Main, 0), "expected nothing to wait for without IPC state")

	mainEndpoint := IPC_Main_init()
	assert(ipcRouteTestQueueIsEmpty(mainEndpoint), "expected the refused message on no queue")
}
