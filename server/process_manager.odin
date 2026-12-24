package server

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:sync"
import "core:thread"
import "core:time"

ProcessType :: enum {
	Network,
	Database,
	Storage, // protocol 26: attachment file I/O (storage.odin)
}

ProcessInfo :: struct {
	type:            ProcessType,
	threadHandle:    rawptr,
	threadID:        int,
	restartCount:    int,
	lastRestartTime: time.Time,
	restartAt:       time.Time,
	isRunning:       bool,
	stopRequested:   bool,
	restartPending:  bool,
}

ProcessManager :: struct {
	networkProcess:  ProcessInfo,
	databaseProcess: ProcessInfo,
	storageProcess:  ProcessInfo,
	config:          ^ServerConfig,
	shouldShutdown:  bool,
	// The process's exit status once it has shut down: not 0 when it stopped by itself because
	// it could not go on (#276).
	exitCode:        int,
	startTime:       time.Time,
	nextThreadID:    int,
	processMutex:    sync.Mutex,
}

ServiceThreadStartData :: struct {
	pm:       ^ProcessManager,
	procType: ProcessType,
}

initProcessManager :: proc(config: ^ServerConfig) -> ProcessManager {
	pm := ProcessManager {
		config         = config,
		shouldShutdown = false,
		startTime      = time.now(),
		nextThreadID   = 1,
	}

	pm.networkProcess.type = .Network
	pm.databaseProcess.type = .Database
	pm.storageProcess.type = .Storage

	IPC_Server_init(&pm.config.networkSocket, pm.config.networkSocketName)
	IPC_Server_init(&pm.config.databaseSocket, pm.config.databaseSocketName)
	if len(pm.config.storageSocketName) == 0 {
		pm.config.storageSocketName = "haychat_storage"
	}
	IPC_Server_init(&pm.config.storageSocket, pm.config.storageSocketName)
	pm.config.mainFd = IPC_Main_init()

	return pm
}

ProcessManager_getProcessInfo :: proc(pm: ^ProcessManager, procType: ProcessType) -> ^ProcessInfo {
	switch procType {
	case .Network:
		return &pm.networkProcess
	case .Database:
		return &pm.databaseProcess
	case .Storage:
		return &pm.storageProcess
	case:
		return nil
	}
}

ProcessManager__serviceThreadEntry :: proc(startDataRaw: rawptr) {
	startData := cast(^ServiceThreadStartData)startDataRaw
	pm := startData.pm
	procType := startData.procType
	free(startData)
	// Thread names for `top -H` and dev/video-measure.sh (the relay is on hc-network).
	switch procType {
	case .Network:
		common.setThreadName("hc-network")
	case .Database:
		common.setThreadName("hc-database")
	case .Storage:
		common.setThreadName("hc-storage")
	}

	sync.mutex_lock(&pm.processMutex)
	procInfo := ProcessManager_getProcessInfo(pm, procType)
	if procInfo != nil {
		procInfo.isRunning = true
	}
	sync.mutex_unlock(&pm.processMutex)

	switch procType {
	case .Network:
		networkServerLoop(pm)
	case .Database:
		databaseServerLoop(pm)
	case .Storage:
		storageServerLoop(pm)
	}

	sync.mutex_lock(&pm.processMutex)
	procInfo = ProcessManager_getProcessInfo(pm, procType)
	if procInfo != nil {
		procInfo.isRunning = false
	}
	sync.mutex_unlock(&pm.processMutex)
}

ProcessManager_restartBackoff :: proc(pm: ^ProcessManager, restartCount: int) -> time.Duration {
	backoff := pm.config.restartBackoffMin
	for i in 1 ..< restartCount {
		_ = i
		if backoff >= pm.config.restartBackoffMax {
			break
		}
		backoff *= 2
	}

	if backoff > pm.config.restartBackoffMax {
		backoff = pm.config.restartBackoffMax
	}
	jitter := time.Duration(rand.float64() * f64(pm.config.restartBackoffMin))
	return backoff + jitter
}

ProcessManager_signalProcess :: proc(pm: ^ProcessManager, procType: ProcessType, msg: Message) {
	switch procType {
	case .Network:
		IPC_Server_send(&pm.config.networkSocket, pm.config.networkFd, msg)
	case .Database:
		IPC_Server_send(&pm.config.databaseSocket, pm.config.databaseFd, msg)
	case .Storage:
		IPC_Server_send(&pm.config.storageSocket, pm.config.storageFd, msg)
	case:
	}
}

ProcessManager_shouldScheduleRestart :: proc(pm: ^ProcessManager, procType: ProcessType) -> bool {
	sync.mutex_lock(&pm.processMutex)
	defer sync.mutex_unlock(&pm.processMutex)

	if pm.shouldShutdown {
		return false
	}

	procInfo := ProcessManager_getProcessInfo(pm, procType)
	if procInfo == nil {
		return false
	}

	return !procInfo.isRunning && !procInfo.restartPending && !procInfo.stopRequested
}

spawnProcess :: proc(pm: ^ProcessManager, procType: ProcessType) -> bool {
	sync.mutex_lock(&pm.processMutex)
	procInfo := ProcessManager_getProcessInfo(pm, procType)
	if procInfo == nil {
		sync.mutex_unlock(&pm.processMutex)
		return false
	}
	if procInfo.isRunning {
		sync.mutex_unlock(&pm.processMutex)
		return true
	}

	threadID := pm.nextThreadID
	pm.nextThreadID += 1
	sync.mutex_unlock(&pm.processMutex)

	startData := new(ServiceThreadStartData)
	startData.pm = pm
	startData.procType = procType

	threadHandle := thread.create_and_start_with_data(
		startData,
		ProcessManager__serviceThreadEntry,
		nil,
		thread.Thread_Priority.Normal,
		true,
	)
	if threadHandle == nil {
		fmt.printfln("[Supervisor] Failed to start %v thread\n", procType)
		free(startData)
		return false
	}

	sync.mutex_lock(&pm.processMutex)
	procInfo = ProcessManager_getProcessInfo(pm, procType)
	procInfo.threadHandle = threadHandle
	procInfo.threadID = threadID
	procInfo.isRunning = true
	procInfo.stopRequested = false
	procInfo.restartPending = false
	sync.mutex_unlock(&pm.processMutex)

	fmt.printfln("[Supervisor] Started %v thread (ID: %d)\n", procType, threadID)
	return true
}

restartProcess :: proc(pm: ^ProcessManager, procType: ProcessType) -> bool {
	now := time.now()
	backoff := time.Duration(0)
	restartCount := 0
	shouldSignal := false

	sync.mutex_lock(&pm.processMutex)
	procInfo := ProcessManager_getProcessInfo(pm, procType)
	if procInfo == nil || pm.shouldShutdown {
		sync.mutex_unlock(&pm.processMutex)
		return false
	}
	if procInfo.restartPending {
		sync.mutex_unlock(&pm.processMutex)
		return true
	}

	restartCount = procInfo.restartCount + 1
	procInfo.lastRestartTime = now
	if restartCount > pm.config.maxRestarts {
		procInfo.restartCount = restartCount
		procInfo.stopRequested = true
		sync.mutex_unlock(&pm.processMutex)
		fmt.printfln("[Supervisor] %v exceeded max restart attempts, not restarting\n", procType)
		return false
	}

	backoff = ProcessManager_restartBackoff(pm, restartCount)
	procInfo.restartCount = restartCount
	procInfo.restartPending = true
	procInfo.stopRequested = true
	procInfo.restartAt = time.time_add(now, backoff)
	shouldSignal = procInfo.isRunning
	if !procInfo.isRunning {
		procInfo.threadHandle = nil
	}
	sync.mutex_unlock(&pm.processMutex)

	fmt.printfln(
		"[Supervisor] Scheduled restart for %v in %v (attempt %d)\n",
		procType,
		backoff,
		restartCount,
	)
	if shouldSignal {
		ProcessManager_signalProcess(pm, procType, ProcessRestart{})
	}
	return true
}

ProcessManager_restartDue :: proc(pm: ^ProcessManager, procType: ProcessType, now: time.Time) {
	shouldSpawn := false

	sync.mutex_lock(&pm.processMutex)
	procInfo := ProcessManager_getProcessInfo(pm, procType)
	if procInfo != nil &&
	   !pm.shouldShutdown &&
	   procInfo.restartPending &&
	   !procInfo.isRunning &&
	   time.time_to_unix_nano(now) >= time.time_to_unix_nano(procInfo.restartAt) {
		procInfo.restartPending = false
		procInfo.stopRequested = false
		shouldSpawn = true
	}
	sync.mutex_unlock(&pm.processMutex)

	if !shouldSpawn {
		return
	}

	if spawnProcess(pm, procType) {
		return
	}

	sync.mutex_lock(&pm.processMutex)
	procInfo = ProcessManager_getProcessInfo(pm, procType)
	if procInfo != nil && !pm.shouldShutdown {
		procInfo.restartPending = true
		procInfo.restartAt = time.time_add(time.now(), pm.config.restartBackoffMin)
	}
	sync.mutex_unlock(&pm.processMutex)
}

ProcessManager_pumpRestarts :: proc(pm: ^ProcessManager) {
	now := time.now()
	ProcessManager_restartDue(pm, .Network, now)
	ProcessManager_restartDue(pm, .Database, now)
	ProcessManager_restartDue(pm, .Storage, now)
}

shutdownAllProcesses :: proc(pm: ^ProcessManager) {
	sync.mutex_lock(&pm.processMutex)
	pm.shouldShutdown = true
	pm.networkProcess.stopRequested = true
	pm.databaseProcess.stopRequested = true
	pm.storageProcess.stopRequested = true
	pm.networkProcess.restartPending = false
	pm.databaseProcess.restartPending = false
	pm.storageProcess.restartPending = false
	sync.mutex_unlock(&pm.processMutex)

	fmt.println("[Shutdown] Signaling service threads to stop...")
	ProcessManager_signalProcess(pm, .Network, ProcessShutdown{})
	ProcessManager_signalProcess(pm, .Database, ProcessShutdown{})
	ProcessManager_signalProcess(pm, .Storage, ProcessShutdown{})

	shutdownStart := time.now()
	for time.since(shutdownStart) < 10 * time.Second {
		sync.mutex_lock(&pm.processMutex)
		allStopped :=
			!pm.networkProcess.isRunning &&
			!pm.databaseProcess.isRunning &&
			!pm.storageProcess.isRunning
		if allStopped {
			pm.networkProcess.threadHandle = nil
			pm.databaseProcess.threadHandle = nil
			pm.storageProcess.threadHandle = nil
			sync.mutex_unlock(&pm.processMutex)
			fmt.println("[Shutdown] All service threads exited")
			return
		}
		sync.mutex_unlock(&pm.processMutex)
		// The exit flags have no condition variable; a short sleep keeps this off the CPU.
		time.sleep(1 * time.Millisecond)
	}

	fmt.println("[Shutdown] Timed out waiting for all service threads to stop")
}
