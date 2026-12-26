# Server: Network Thread And IPC

- `docs/server-networking.md` describes the threads, the IPC queues, and the network loop.
- Service threads name themselves (`common.setThreadName` in `ProcessManager__serviceThreadEntry`): `hc-network` (ENet, the voice and video relays), `hc-database`, `hc-storage`; the main thread is the router. `top -H` and `dev/video-measure.sh` (#212) read CPU time per thread by these names.
- The network loop drains every queued IPC message (up to `NETWORK_IPC_DRAIN_LIMIT`) before it services ENet, flushes once per pass, and waits at most `NETWORK_SERVICE_TIMEOUT_MS` (2 ms) in `host_service`. Do not add per-send `host_flush` calls or longer service timeouts: fan-out depends on the drain keeping up.
- `networkDrainIPC` takes the IPC fd and a `NetworkIPCHandlers` callback set, so tests drive it through the real queue without ENet (`network_throughput_test.odin`). Handlers borrow `msg.data`; the drain frees it.
- IPC queues are `IPC_Ring` ring buffers. A consumer that finds its queue empty calls `IPC_Client_wait` with a timeout instead of `thread.yield()` or a fixed sleep; every push signals the destination's condition variable.
- Per-packet logging goes behind `serverLogLevelIsDebug(config.logLevel)` (`HAYCHAT_LOG_LEVEL=debug`). Never log every packet at the default level.
- `NetworkSendData.unreliable` and `NetworkBroadcast.unreliable` default to `false`, which is reliable delivery. Only real-time media should set it.
- There is no network worker pool. Do work that must happen on the network thread in the loop itself, or design a pool that parks on a condition variable.
- No server loop calls `free_all(context.temp_allocator)`, so whatever the router, database, or network loop allocates from the temporary allocator stays allocated for the life of the process. Allocate per-message and per-request scratch on the heap and free it (`make` with `defer delete`), as `MainRouterState_handleJoinVoiceMemberCheckResult` does. Only code that runs once at startup, such as config loading and migrations, uses `context.temp_allocator`.
