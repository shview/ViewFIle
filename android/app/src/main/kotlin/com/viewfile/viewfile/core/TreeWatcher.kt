package com.viewfile.viewfile.core

import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.MediaStore
import android.util.Log
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * 前台实时监听（“无常驻”设计的一部分：只在 app 可见期间存在）。
 * 事件只作为“触发信号”，静默 2s 后由 Engine 跑增量对账拿到精确结果。
 *
 * - 特权模式：原生 vfwatch 以 inotify 监听一组优先目录。
 * - 无完整原生覆盖时：MediaStore 信号与前台有限轮询补扫共享目录。
 */
class TreeWatcher(
    private val context: Context,
    private val index: SearchIndex,
    val mode: WatcherMode,
    /** null means the native event stream had a gap and requires a full sync. */
    private val onDirty: (Set<String>?) -> Unit,
    private val activitySourceId: Long,
    private val onDirtyActivity: (WatcherDirtyActivity) -> Unit,
    private val eligibleDirectory: (String) -> Boolean = { true },
    private val configuredSharedRoots: () -> List<String> = { emptyList() },
    private val eligibleSharedProbe: (String) -> Boolean = { true },
    private val lowLatency: () -> Boolean = { false },
) {
    private val handler = Handler(Looper.getMainLooper())
    private val lifecycleLock = Any()
    private var mediaObserver: ContentObserver? = null
    private var fallbackPoll: ScheduledFuture<*>? = null
    private val recentSharedPaths = LinkedHashSet<String>()
    private var installedNativePaths: Set<String> = emptySet()
    /** 在跑的辅助进程那份清单是按这个容量选的；清单没变就不必重启。 */
    private var watchCapacity: Int? = null
    private var rootProc: Process? = null
    private var rootProcGeneration = 0L
    private var generation = 0L
    @Volatile private var running = false
    @Volatile private var rootMode = false
    @Volatile private var dirtySession = 0L // changes only across start/stop, not helper refresh
    // The following debounce state is owned exclusively by [handler]'s looper.
    private var dirtyRunnable: Runnable? = null
    // 一次积累的脏目录先合在一起再分给两条 lane；特权区批量列举便宜，按它的上限来。
    private val dirtyAccumulator = DirtyScopeAccumulator(MAX_PRIVILEGED_DIRTY_SYNC_SCOPE)
    private var firstDirtyAt = 0L

    companion object {
        private const val TAG = "ViewFile/Watch"
        private const val MAX_DELAY_MS = 10000L  // 持续变动时的最长拖延
        private const val HELPER_STATE_PREFS = "vfwatch_helper_state"
        private const val PREF_BACKEND = "backend"
        private const val PREF_HELPER_PATH = "helper_path"
        private const val SHARED_ROOT = "/storage/emulated/0"
        private const val NATIVE_WATCH_BUDGET = 32_768
        private const val MAX_RECENT_SHARED_PATHS = 12
        private const val FALLBACK_INTERVAL_MS = 2_500L
        private const val FALLBACK_SCAN_WIDTH = 24
        private const val FALLBACK_ITERATOR_BUDGET = 128
        private const val PRIVILEGED_SAMPLE_PERIOD = 12
        private const val PRIVILEGED_SAMPLE_WIDTH = 4
        private val sharedHotPaths = setOf(
            SHARED_ROOT, "$SHARED_ROOT/Download", "$SHARED_ROOT/DCIM",
            "$SHARED_ROOT/Pictures", "$SHARED_ROOT/Documents",
        )
        private val fallbackExecutor = ScheduledThreadPoolExecutor(1) { runnable ->
            Thread(runnable, "vf-watch-fallback").apply { isDaemon = true }
        }.apply { removeOnCancelPolicy = true }

        private fun canPollShared(path: String): Boolean =
            (path == SHARED_ROOT || path.startsWith("$SHARED_ROOT/")) &&
                !path.startsWith("$SHARED_ROOT/Android/")

        /** 进程级单一协调器：所有 TreeWatcher 实例共用，不持有过期 Context。 */
        private val coordinatorLock = Any()
        private val coordinatorExec = Executors.newSingleThreadExecutor { r ->
            Thread(r, "vf-watch-lifecycle").apply { isDaemon = true }
        }
        private var coordinatorEpoch = 0L
        private var desiredOwner: TreeWatcher? = null
        private var helperMayExist = false
        private var helperBackend: WatcherHelperBackend? = null
        private var helperIdentityPattern: String? = null
        private var orphanPreflightState = WatcherOrphanPreflightState()

        private fun enqueueStart(
            owner: TreeWatcher,
            prepare: (Long) -> Boolean,
            action: (Long) -> Unit,
        ) {
            synchronized(coordinatorLock) {
                val transition = planGlobalWatcherStart(
                    GlobalWatcherCoordinatorState(desiredOwner, coordinatorEpoch, helperMayExist),
                    owner,
                )
                if (!prepare(transition.ticket)) return
                coordinatorEpoch = transition.state.epoch
                desiredOwner = owner
                coordinatorExec.execute { action(transition.ticket) }
            }
        }

        private fun enqueueRefresh(
            owner: TreeWatcher,
            prepare: (Long) -> Boolean,
            action: (Long) -> Unit,
        ) {
            synchronized(coordinatorLock) {
                if (desiredOwner !== owner) return
                val ticket = coordinatorEpoch + 1
                if (!prepare(ticket)) return
                coordinatorEpoch = ticket
                coordinatorExec.execute { action(ticket) }
            }
        }

        private fun enqueueStop(
            owner: TreeWatcher,
            prepare: (Long) -> Boolean,
            action: (Long, Boolean) -> Unit,
        ) {
            synchronized(coordinatorLock) {
                val transition = planGlobalWatcherStop(
                    GlobalWatcherCoordinatorState(desiredOwner, coordinatorEpoch, helperMayExist),
                    owner,
                )
                if (!prepare(transition.ticket)) return
                coordinatorEpoch = transition.state.epoch
                if (transition.ownsGlobalStop) desiredOwner = null
                coordinatorExec.execute {
                    action(transition.ticket, transition.ownsGlobalStop)
                }
            }
        }

        private fun enqueueBackground(action: () -> Unit) {
            synchronized(coordinatorLock) { coordinatorExec.execute(action) }
        }

        private fun isCurrentOwner(owner: TreeWatcher, ticket: Long): Boolean =
            synchronized(coordinatorLock) {
                desiredOwner === owner && coordinatorEpoch == ticket
            }

        private fun markHelperLaunched(
            useShizuku: Boolean,
            identityPattern: String,
        ) {
            synchronized(coordinatorLock) {
                helperMayExist = true
                helperBackend = if (useShizuku) WatcherHelperBackend.SHIZUKU
                else WatcherHelperBackend.SU
                helperIdentityPattern = identityPattern
            }
        }

        private fun claimGlobalCleanup(
            owner: TreeWatcher,
            ticket: Long,
            stopRequest: Boolean,
        ): WatcherCleanupTarget? = synchronized(coordinatorLock) {
            val allowed = mayUseGlobalWatcherPkill(
                GlobalWatcherCoordinatorState(desiredOwner, coordinatorEpoch, helperMayExist),
                owner,
                ticket,
                stopRequest,
            )
            if (!allowed) null else {
                val backend = helperBackend ?: WatcherHelperBackend.UNKNOWN
                val identity = helperIdentityPattern ?: return@synchronized null
                helperMayExist = false
                helperBackend = null
                helperIdentityPattern = null
                WatcherCleanupTarget(backend, identity)
            }
        }

        private fun restoreCleanupNeeded(target: WatcherCleanupTarget) {
            synchronized(coordinatorLock) {
                helperMayExist = true
                helperBackend = target.backend
                helperIdentityPattern = target.identityPattern
            }
        }

        private fun hasKnownHelper(): Boolean =
            synchronized(coordinatorLock) { helperMayExist }

        private fun needsOrphanPreflight(identityPattern: String): Boolean =
            synchronized(coordinatorLock) {
                needsWatcherOrphanPreflight(orphanPreflightState, identityPattern)
            }

        private fun markOrphanPreflightDone(identityPattern: String) {
            synchronized(coordinatorLock) {
                orphanPreflightState =
                    completeWatcherOrphanPreflight(orphanPreflightState, identityPattern)
            }
        }
    }

    fun start() {
        val useRoot = mode == WatcherMode.SU
        val useShizuku = mode == WatcherMode.SHIZUKU
        enqueueStart(this, prepare = { ticket ->
            synchronized(lifecycleLock) {
                if (running) false else {
                    running = true
                    rootMode = useRoot || useShizuku
                    usingShizuku = useShizuku && !useRoot
                    // 每次新会话都重新给 fanotify 一次机会：上次可能是别的进程占着配额/权限。
                    fanWatcherUnavailable = false
                    fanWatcherActive = false
                    generation = ticket
                    dirtySession++
                    true
                }
            }
        }) { ticket ->
            if (useRoot || useShizuku) runRootTransition(ticket, useShizuku && !useRoot)
            else runMediaTransition(ticket)
        }
    }

    @Volatile private var usingShizuku = false
    /** 本次实例监视的目录数（0 = 空库期误启，需要被替换） */
    @Volatile var watchedDirCount = 0
        private set

    /**
     * fanotify 单点监听是否在生效。生效时清单里只有几个挂载点，不再喂三万个目录，
     * 「不在清单里的目录」这个限制也就不存在了。事件是 `F <path>`。
     */
    @Volatile private var fanWatcherActive = false

    /** 本会话内 fanotify 已经失败过，就不再重试，直接走逐目录 inotify。 */
    @Volatile private var fanWatcherUnavailable = false

    fun isRunning() = running

    /**
     * 诊断用：监听现在是怎么跑的、覆盖到哪。纯读 volatile 字段，不加锁、不触发任何重建。
     * mode 的含义：fanotify = 单挂载点监听；inotify = 逐目录监听且辅助进程在跑；
     * fallback = 只有媒体观察 + 轮询（辅助进程没起来或覆盖被丢弃）；none = 没在监听。
     */
    fun diagnostics(): Map<String, Any?> {
        val mode = when {
            !running -> "none"
            fanWatcherActive -> "fanotify"
            rootProc?.isAlive == true && watchedDirCount > 0 -> if (usingShizuku) "shizuku" else "inotify"
            else -> "fallback"
        }
        return mapOf(
            "mode" to mode,
            "rootMode" to rootMode,
            "watchedDirs" to watchedDirCount,
            "installedDirs" to installedNativePaths.size,
            "fanUnavailable" to fanWatcherUnavailable,
            "fallbackPoll" to (fallbackPoll != null),
            "mediaObserver" to (mediaObserver != null),
        )
    }

    internal fun rememberSharedDirectories(paths: Set<String>) = synchronized(lifecycleLock) {
        for (path in paths.filter { canPollShared(it) && eligibleSharedProbe(it) }) {
            recentSharedPaths.remove(path)
            recentSharedPaths.add(path)
        }
        while (recentSharedPaths.size > MAX_RECENT_SHARED_PATHS) {
            recentSharedPaths.remove(recentSharedPaths.first())
        }
    }

    private fun hotPaths(): Set<String> = synchronized(lifecycleLock) {
        val paths = sharedHotPaths + recentSharedPaths + configuredSharedRoots()
        paths.filterTo(LinkedHashSet()) { canPollShared(it) && eligibleSharedProbe(it) }
    }

    private fun isPrivilegedDirectory(path: String): Boolean {
        if (!rootMode) return false
        fun under(root: String) = path == root || path.startsWith("$root/")
        return under("$SHARED_ROOT/Android") || under("/data/local/tmp") ||
            (mode == WatcherMode.SU && under("/data/data"))
    }

    /** root 辅助进程监听；全局 watch 上限只读检查，全程在 lifecycle executor。 */
    private fun runRootTransition(requestGeneration: Long, useShizuku: Boolean) {
        // generation 更新与 execute() 投递可能来自不同线程；旧任务必须在清理前就拒绝。
        if (!isDesired(requestGeneration, requireRoot = true)) return
        val bin = Engine.nativeHelperPath()
        val identityPattern = bin?.let(::nativeHelperIdentityPattern)
        if (bin == null || identityPattern == null) {
            Log.w(TAG, "missing or unsafe ViewFile helper identity; fallback to media observer")
            installMediaObserverIfCurrent(requestGeneration)
            return
        }
        val backend = if (useShizuku) WatcherHelperBackend.SHIZUKU
        else WatcherHelperBackend.SU
        if (!hasKnownHelper()) {
            val preflight = cleanupCrossProcessOrphanIfNeeded(backend)
            if (postCleanupMode(preflight) == WatcherPostCleanupMode.MEDIA_FALLBACK) {
                Log.e(TAG, "native orphan preflight failed via $backend; " +
                        "root watcher launch blocked and falling back to media observer")
                installMediaObserverIfCurrent(requestGeneration)
                return
            }
        }
        val replacingCoverage = synchronized(lifecycleLock) {
            rootProc != null || mediaObserver != null
        }
        val cleanup = cleanupPublishedResources(
            requestGeneration,
            stopRequest = false,
            cleanupBackendOverride = backend,
        )
        if (postCleanupMode(cleanup) == WatcherPostCleanupMode.MEDIA_FALLBACK) {
            Log.e(TAG, "native helper cleanup uncertain; root watcher launch blocked " +
                    "and falling back to media observer")
            installMediaObserverIfCurrent(requestGeneration)
            return
        }
        if (!isDesired(requestGeneration, requireRoot = true)) return
        // fanotify 只在真 root 下有用（Shizuku 是 shell 身份，mark 不了 /data）。
        // 成功就直接返回：不再喂三万个目录，也不再受 inotify 目录预算限制。
        if (!useShizuku && tryStartFanWatcher(requestGeneration, backend, bin, replacingCoverage)) return
        val cap = readWatchCapacity(useShizuku)
        val selection = selectWatchDirs(cap)
        val candidates = selection.candidates
        val dirs = selection.dirs
        if (dirs.isEmpty()) {
            Log.w(TAG, "native watch scope unavailable: candidates=${candidates.size} capacity=$cap")
            installMediaObserverIfCurrent(requestGeneration)
            return
        }
        val indexableDirectoryCount = candidates.count(WatcherEventFilter::shouldTriggerSync)
        val partialCoverage = dirs.size < indexableDirectoryCount
        if (!isDesired(requestGeneration, requireRoot = true)) return
        var startupDecision: CountDownLatch? = null
        var startupProcess: Process? = null
        try {
            if (!persistHelperPending(backend, bin)) {
                Log.e(TAG, "cannot persist native helper ownership; launch blocked")
                installMediaObserverIfCurrent(requestGeneration)
                return
            }
            val p = if (useShizuku) {
                ShizukuShell.newProcess(arrayOf(bin))
            } else {
                // nsenter 进 PID1 命名空间：同 SuShell，避免 app 视图过滤
                ProcessBuilder("su", "-c", "nsenter -t 1 -m " + shq(bin)).start()
            }
            startupProcess = p
            markHelperLaunched(useShizuku, identityPattern)
            val ready = AtomicReference<WatcherProtocol.Ready?>(null)
            val firstLine = AtomicReference<String?>(null)
            val readyLatch = CountDownLatch(1)
            val decisionLatch = CountDownLatch(1)
            startupDecision = decisionLatch
            val accepted = AtomicBoolean(false)
            val stderr = StringBuffer()

            // 喂目录清单（原始路径）
            Thread({
                try {
                    val w = BufferedWriter(OutputStreamWriter(p.outputStream))
                    for (path in dirs) {
                        val watchedPath = if (useShizuku) path else RootScanner.toRaw(path)
                        w.write(watchedPath + "\n")
                    }
                    w.write(".\n")
                    w.flush()
                    w.close()
                } catch (t: Throwable) {
                    Log.w(TAG, "feed dirs failed: ${t.message}")
                }
            }, "vf-watch-feed").apply { isDaemon = true }.start()

            // stdout 只有这一个 reader：先完成 ready 握手，再由同一线程分发事件。
            Thread({
                try {
                    BufferedReader(InputStreamReader(p.inputStream)).use { r ->
                        val line = r.readLine()
                        firstLine.set(line)
                        ready.set(WatcherProtocol.parseReady(line))
                        readyLatch.countDown()
                        decisionLatch.await()
                        if (!accepted.get()) return@use
                        while (true) {
                            val event = r.readLine() ?: break
                            val ordinal = WatcherProtocol.parseDirtyOrdinal(event, dirs.size)
                            if (ordinal == null) {
                                enqueueProtocolFailure(requestGeneration, p,
                                    "invalid event: ${event.take(80)}")
                                return@use
                            }
                            val dirtyDirectory = dirs[ordinal]
                            if (WatcherEventFilter.shouldTriggerSync(dirtyDirectory)) {
                                markDirty(dirtyDirectory)
                            }
                        }
                    }
                } catch (_: Throwable) {
                    readyLatch.countDown()
                }
                if (accepted.get()) {
                    Log.w(TAG, "vfwatch exited${if (stderr.isNotBlank()) ": ${stderr.take(200)}" else ""}")
                    enqueueProtocolFailure(requestGeneration, p, "native watcher exited")
                }
            }, "vf-watch-read").apply { isDaemon = true }.start()
            Thread({
                try {
                    p.errorStream.bufferedReader().use { r ->
                        val buf = CharArray(256)
                        while (stderr.length < 1000) {
                            val n = r.read(buf)
                            if (n < 0) break
                            stderr.append(buf, 0, minOf(n, 1000 - stderr.length))
                        }
                    }
                } catch (_: Throwable) {}
            }, "vf-watch-err").apply { isDaemon = true }.start()

            val deadline = System.nanoTime() +
                TimeUnit.MILLISECONDS.toNanos(WatcherProtocol.READY_TIMEOUT_MS)
            var received = false
            while (isDesired(requestGeneration, requireRoot = true)) {
                val remaining = deadline - System.nanoTime()
                if (remaining <= 0) break
                try {
                    if (readyLatch.await(
                            minOf(TimeUnit.NANOSECONDS.toMillis(remaining), 100L),
                            TimeUnit.MILLISECONDS,
                        )
                    ) {
                        received = true
                        break
                    }
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                }
            }
            val handshake = ready.get()
            val stillDesired = isDesired(requestGeneration, requireRoot = true)
            val healthy = stillDesired && received && handshake != null && p.isAlive &&
                    WatcherProtocol.coversExpected(dirs.size, handshake)
            if (!healthy) {
                decisionLatch.countDown()
                val reason = when {
                    !stillDesired -> "lifecycle request superseded during ready handshake"
                    !received -> "ready timeout"
                    handshake == null -> "invalid ready handshake: ${firstLine.get()}"
                    !p.isAlive -> "process exited during ready handshake"
                    else -> "incomplete coverage: requested=${handshake.requested} " +
                            "installed=${handshake.installed} expected=${dirs.size}"
                }
                Log.w(TAG, "$reason; stopping native watcher and falling back")
                cleanupProcess(p, requestGeneration,
                    allowGlobalPkill = isCurrentOwner(this, requestGeneration))
                installMediaObserverIfCurrent(requestGeneration)
                return
            }
            val committed = synchronized(lifecycleLock) {
                if (isDesiredLocked(requestGeneration, requireRoot = true) && rootProc == null) {
                    rootProc = p
                    rootProcGeneration = requestGeneration
                    watchedDirCount = handshake.installed
                    installedNativePaths = dirs.toHashSet()
                    watchCapacity = cap
                    accepted.set(true)
                    true
                } else false
            }
            decisionLatch.countDown()
            if (!committed) {
                // lifecycle executor 串行：继任者尚未启动，可安全清理本次 helper。
                cleanupProcess(p, requestGeneration,
                    allowGlobalPkill = isCurrentOwner(this, requestGeneration))
                return
            }
            startupProcess = null // 所有权已转交给 rootProc
            Log.i(TAG, "root watcher ready via ${if (useShizuku) "shizuku" else "su"} " +
                    "($bin, requested=${handshake.requested}, installed=${handshake.installed}, " +
                    "indexed=$indexableDirectoryCount)")
            if (handshake.installed < handshake.requested) {
                // 少数目录装不上不影响其余目录的事件；缺口由周期性的全量发现兜住。
                Log.w(TAG, "native watcher accepted ${handshake.installed}/${handshake.requested} " +
                        "watched dirs, remainder covered by the periodic privileged walk")
            }
            if (partialCoverage) installMediaObserverIfCurrent(requestGeneration)
            if (replacingCoverage) markDirty(null)
        } catch (t: Throwable) {
            Log.w(TAG, "start root watcher failed: ${t.message}, fallback")
            startupDecision?.countDown()
            startupProcess?.let {
                cleanupProcess(it, requestGeneration,
                    allowGlobalPkill = isCurrentOwner(this, requestGeneration))
            }
            installMediaObserverIfCurrent(requestGeneration)
        }
    }

    /**
     * 试一次单点 fanotify（只在真 root 下）。成功就把进程交给 rootProc 并返回 true，
     * 调用方不再走「喂三万个目录」的 inotify 路径。
     *
     * 失败的处理：清理进程、记一条日志、本会话不再重试，返回 false 让调用方退回 inotify。
     * 事件流中途出问题走 [enqueueProtocolFailure]（和 inotify 一样先回退到媒体观察 + 全量发现，
     * 下一次 refresh 会重新拉起 inotify 辅助进程，因为 [fanWatcherUnavailable] 已经置上）。
     */
    private fun tryStartFanWatcher(
        requestGeneration: Long,
        backend: WatcherHelperBackend,
        bin: String,
        replacingCoverage: Boolean,
    ): Boolean {
        if (fanWatcherUnavailable || usingShizuku) return false
        val identityPattern = nativeHelperIdentityPattern(bin) ?: run {
            Log.w(TAG, "missing or unsafe ViewFile helper identity; fanotify skipped")
            return false
        }
        val roots = WatcherProtocol.FAN_MARK_ROOTS
        if (!persistHelperPending(backend, bin)) {
            Log.w(TAG, "cannot persist native helper ownership; fanotify launch blocked")
            fanWatcherUnavailable = true
            return false
        }
        var startupProcess: Process? = null
        try {
            val p = ProcessBuilder("su", "-c", "nsenter -t 1 -m " + shq(bin)).start()
            startupProcess = p
            markHelperLaunched(false, identityPattern)
            val ready = AtomicReference<WatcherProtocol.Ready?>(null)
            val firstLine = AtomicReference<String?>(null)
            val readyLatch = CountDownLatch(1)
            val decisionLatch = CountDownLatch(1)
            val accepted = AtomicBoolean(false)
            val stderr = StringBuffer()

            // fanotify 模式先声明模式，再喂挂载点清单（只有几条，不再是三万个目录）。
            Thread({
                try {
                    BufferedWriter(OutputStreamWriter(p.outputStream)).use { w ->
                        for (line in WatcherProtocol.fanFeedLines(roots)) w.write(line + "\n")
                        w.flush()
                    }
                } catch (t: Throwable) {
                    Log.w(TAG, "fanotify feed failed: ${t.message}")
                }
            }, "vf-fan-feed").apply { isDaemon = true }.start()

            Thread({
                try {
                    BufferedReader(InputStreamReader(p.inputStream)).use { r ->
                        val line = r.readLine()
                        firstLine.set(line)
                        ready.set(WatcherProtocol.parseReady(line))
                        readyLatch.countDown()
                        decisionLatch.await()
                        if (!accepted.get()) return@use
                        while (true) {
                            val event = r.readLine() ?: break
                            if (!handleFanEvent(event)) return@use
                        }
                    }
                } catch (_: Throwable) {
                    readyLatch.countDown()
                }
                if (accepted.get()) {
                    Log.w(TAG, "vfwatch(fanotify) exited" +
                            if (stderr.isNotBlank()) ": ${stderr.take(200)}" else "")
                    enqueueProtocolFailure(requestGeneration, p, "fanotify watcher exited")
                }
            }, "vf-fan-read").apply { isDaemon = true }.start()
            Thread({
                try {
                    p.errorStream.bufferedReader().use { r ->
                        val buf = CharArray(256)
                        while (stderr.length < 1000) {
                            val n = r.read(buf)
                            if (n < 0) break
                            stderr.append(buf, 0, minOf(n, 1000 - stderr.length))
                        }
                    }
                } catch (_: Throwable) {}
            }, "vf-fan-err").apply { isDaemon = true }.start()

            val received = awaitReady(readyLatch)
            val handshake = ready.get()
            val healthy = isDesired(requestGeneration, requireRoot = true) && received &&
                    handshake != null && p.isAlive &&
                    handshake.mode == WatcherProtocol.WatchMode.FANOTIFY &&
                    WatcherProtocol.coversExpected(roots.size, handshake)
            if (!healthy) {
                fanWatcherUnavailable = true
                decisionLatch.countDown()
                Log.w(TAG, "fanotify unavailable " +
                        "(ready=${firstLine.get() ?: "none"}, stderr=${stderr.take(200)}); " +
                        "falling back to per-directory inotify")
                cleanupProcess(p, requestGeneration,
                    allowGlobalPkill = isCurrentOwner(this, requestGeneration))
                return false
            }
            val committed = synchronized(lifecycleLock) {
                if (isDesiredLocked(requestGeneration, requireRoot = true) && rootProc == null) {
                    rootProc = p
                    rootProcGeneration = requestGeneration
                    // fanotify 覆盖的是整个挂载点：目录数按「全覆盖」记，并且不再有 inotify 清单。
                    watchedDirCount = Int.MAX_VALUE
                    installedNativePaths = emptySet()
                    watchCapacity = null
                    fanWatcherActive = true
                    accepted.set(true)
                    true
                } else false
            }
            decisionLatch.countDown()
            if (!committed) {
                fanWatcherActive = false
                cleanupProcess(p, requestGeneration,
                    allowGlobalPkill = isCurrentOwner(this, requestGeneration))
                return false
            }
            startupProcess = null
            // 共享存储（/storage/emulated/0）是独立的 FUSE 挂载，fanotify 的挂载 mark
            // 不一定覆盖得到；媒体观察 + 兜底轮询照旧装着，共享区才不会退化成只靠全量遍历。
            installMediaObserverIfCurrent(requestGeneration)
            Log.i(TAG, "fanotify watcher ready via su " +
                    "(marks ${handshake.installed}/${roots.size}, roots=${roots.joinToString(",")})")
            if (replacingCoverage) markDirty(null)
            return true
        } catch (t: Throwable) {
            fanWatcherUnavailable = true
            fanWatcherActive = false
            Log.w(TAG, "fanotify start failed: ${t.message}; falling back to per-directory inotify")
            startupProcess?.let {
                cleanupProcess(it, requestGeneration,
                    allowGlobalPkill = isCurrentOwner(this, requestGeneration))
            }
            return false
        }
    }

    /** 等到 ready 行或超时；超时/被替换都返回 false。 */
    private fun awaitReady(latch: CountDownLatch): Boolean {
        val deadline = System.nanoTime() +
            TimeUnit.MILLISECONDS.toNanos(WatcherProtocol.READY_TIMEOUT_MS)
        while (true) {
            val remaining = deadline - System.nanoTime()
            if (remaining <= 0) return false
            try {
                if (latch.await(minOf(TimeUnit.NANOSECONDS.toMillis(remaining), 100L),
                        TimeUnit.MILLISECONDS)) {
                    return true
                }
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return false
            }
        }
    }

    /**
     * 处理一条 fanotify 事件。返回 false 表示这一行不符合协议（调用方按失败收场、退回 inotify）。
     * 路径映射不到的（不在索引范围内）只忽略，不放大成整范围同步。
     */
    private fun handleFanEvent(event: String?): Boolean {
        if (event.isNullOrBlank()) return false
        val path = WatcherProtocol.parseDirtyPath(event) ?: run {
            Log.w(TAG, "invalid fanotify event: ${(event ?: "").take(80)}")
            return false
        }
        val directory = resolveFanDirtyDirectory(path, { index.containsDir(it) }, ::dirtyParent)
        if (directory == null) {
            Log.d(TAG, "fanotify path outside the index: ${path.take(120)}")
            return true
        }
        if (WatcherEventFilter.shouldTriggerSync(directory)) markDirty(directory)
        return true
    }
    /** reader 只投递失败；shell 清理和 observer 注册不占用主线程。 */
    private fun enqueueProtocolFailure(
        failedGeneration: Long,
        process: Process,
        reason: String,
    ) {
        enqueueBackground {
            val current = synchronized(lifecycleLock) {
                shouldHandleWatcherFailure(running, rootProc, process) &&
                        rootProcGeneration == failedGeneration && generation == failedGeneration
            } && isCurrentOwner(this, failedGeneration)
            if (!current) {
                cleanupProcess(process, requestGeneration = failedGeneration,
                    allowGlobalPkill = false)
                return@enqueueBackground
            }
            Log.w(TAG, "$reason; stopping native watcher and falling back")
            cleanupPublishedResources(failedGeneration, stopRequest = false)
            installMediaObserverIfCurrent(failedGeneration)
            markDirty(null)
        }
    }

    /** Read the available limit, leaving the global sysctl unchanged. */
    private fun readWatchCapacity(useShizuku: Boolean): Int {
        val command = "cat /proc/sys/fs/inotify/max_user_watches"
        val result = if (useShizuku) ShizukuShell.run(command, 3_000)
        else SuShell.run(command, 3_000)
        return if (result.ok) result.out.trim().toIntOrNull()?.coerceIn(0, WatcherProtocol.MAX_WATCH)
            ?: 0 else 0
    }

    private fun runMediaTransition(requestGeneration: Long) {
        if (!isDesired(requestGeneration, requireRoot = false)) return
        cleanupPublishedResources(requestGeneration, stopRequest = false)
        installMediaObserverIfCurrent(requestGeneration)
    }

    private fun installMediaObserverIfCurrent(requestGeneration: Long) {
        if (!isDesired(requestGeneration, requireRoot = false)) return
        val obs = object : ContentObserver(handler) {
            override fun onChange(selfChange: Boolean, uri: Uri?) {
                if (!isFallbackCurrent(requestGeneration, this)) return
                hotPaths().asSequence().filter { it != SHARED_ROOT }.forEach(::markDirty)
            }
        }
        val registered = runCatching {
            context.contentResolver.registerContentObserver(
                MediaStore.Files.getContentUri("external"), true, obs)
        }.onFailure { Log.w(TAG, "MediaStore registration failed", it) }.isSuccess
        val committed = synchronized(lifecycleLock) {
            if (isDesiredLocked(requestGeneration, requireRoot = false) && mediaObserver == null) {
                mediaObserver = obs
                if (rootProc == null) watchedDirCount = Int.MAX_VALUE
                fallbackPoll = startFallbackPoll(requestGeneration, obs, installedNativePaths)
                true
            } else false
        }
        if (!committed && registered) {
            runCatching { context.contentResolver.unregisterContentObserver(obs) }
        }
        if (committed) {
            Log.i(TAG, "foreground fallback active: media=$registered native=" +
                    "${synchronized(lifecycleLock) { rootProc != null }} sharedHot=${hotPaths().size}")
        }
    }

    private fun isFallbackCurrent(requestGeneration: Long, observer: ContentObserver): Boolean =
        synchronized(lifecycleLock) {
            isDesiredLocked(requestGeneration, requireRoot = false) && mediaObserver === observer
        }

    private fun startFallbackPoll(
        requestGeneration: Long,
        observer: ContentObserver,
        covered: Set<String>,
    ): ScheduledFuture<*> {
        var paths: Iterator<String> = emptyList<String>().iterator()
        var privilegedPaths: Iterator<String> = emptyList<String>().iterator()
        var tick = 0
        return fallbackExecutor.scheduleWithFixedDelay({
            try {
                if (!isFallbackCurrent(requestGeneration, observer)) return@scheduleWithFixedDelay
                val hot = hotPaths()
                val dirty = LinkedHashSet<String>()
                val roots = configuredSharedRoots()
                fun probe(path: String, force: Boolean = false) {
                    val recorded = index.dirMtime(path)
                    if (recorded == null) {
                        if (path in roots && File(path).isDirectory) dirty.add(path)
                        return
                    }
                    val current = File(path).lastModified()
                    if (current > 0 && (force || current != recorded)) dirty.add(path)
                    if (current == 0L && path != SHARED_ROOT) dirtyParent(path)?.let(dirty::add)
                }
                val forceHot = tick % 4 == 0
                for (path in hot) {
                    // A forced root hint would invalidate in-flight listings across shared storage.
                    probe(path, force = forceHot && path != SHARED_ROOT)
                }
                if (!paths.hasNext()) paths = index.directoryPathIterator()
                var probed = 0
                for (i in 0 until FALLBACK_ITERATOR_BUDGET) {
                    if (!paths.hasNext() || probed >= FALLBACK_SCAN_WIDTH) break
                    val path = paths.next()
                    if (canPollShared(path) && path !in hot && eligibleSharedProbe(path)) {
                        probe(path)
                        probed++
                    }
                }
                // fanotify 生效时特权区已经是整挂载点覆盖，不需要再抽样特权目录
                // （抽样是 inotify 清单装不下时用来兜底的）。
                if (++tick % PRIVILEGED_SAMPLE_PERIOD == 0 && rootMode && !fanWatcherActive) {
                    roots.filterTo(dirty) { isPrivilegedDirectory(it) && it !in covered && eligibleDirectory(it) }
                    if (!privilegedPaths.hasNext()) privilegedPaths = index.directoryPathIterator()
                    var sampled = 0
                    for (i in 0 until FALLBACK_ITERATOR_BUDGET) {
                        if (!privilegedPaths.hasNext() || sampled >= PRIVILEGED_SAMPLE_WIDTH) break
                        val path = privilegedPaths.next()
                        if (isPrivilegedDirectory(path) && path !in covered && eligibleDirectory(path) &&
                            WatcherEventFilter.shouldTriggerSync(path)) {
                            dirty.add(path)
                            sampled++
                        }
                    }
                    if (sampled > 0) Log.i(TAG, "privileged fallback sample dirs=$sampled")
                }
                if (dirty.isNotEmpty()) {
                    handler.post {
                        if (isFallbackCurrent(requestGeneration, observer)) {
                            if (!forceHot) Log.i(TAG, "shared fallback changed dirs=${dirty.size}")
                            onDirty(dirty)
                        }
                    }
                }
            } catch (error: Exception) {
                Log.w(TAG, "shared storage fallback probe failed", error)
            }
        }, 300, FALLBACK_INTERVAL_MS, TimeUnit.MILLISECONDS)
    }

    /** 同步完成后调用：特权模式重启辅助进程以覆盖新增目录 */
    fun refreshRootProcess(fallbackOnly: Boolean = false) {
        enqueueRefresh(this, prepare = { ticket ->
            synchronized(lifecycleLock) {
                when {
                    !running || !rootMode -> false
                    fallbackOnly && rootProc?.isAlive == true -> false
                    // 清单没变就不重启：重启是一次 su，交接期间的事件会丢，还会连带一次全量发现。
                    !fallbackOnly && watchListUnchangedLocked() -> {
                        Log.i(TAG, "native watch list unchanged; keeping helper")
                        false
                    }
                    else -> {
                        generation = ticket
                        true
                    }
                }
            }
        }) { ticket -> runRootTransition(ticket, usingShizuku) }
    }

    private class WatchSelection(val candidates: List<String>, val dirs: List<String>)

    /** 该交给辅助进程的清单：热度优先，其次共享区，其余按索引顺序，到容量为止。 */
    private fun selectWatchDirs(capacity: Int): WatchSelection {
        // Ordinals refer to this one immutable request list for the helper's lifetime.
        val configuredParents = configuredSharedRoots().flatMapTo(LinkedHashSet()) { root ->
            generateSequence(dirtyParent(root), ::dirtyParent)
                .takeWhile { IndexScope.contains(SHARED_ROOT, it) }.toList()
        }
        val indexed = index.directoryPaths()
        val candidates = if (configuredParents.isEmpty()) indexed else {
            (indexed + configuredParents).filter(eligibleDirectory).distinct()
        }
        val dirs = WatcherProtocol.prioritizeDirectories(
            candidates, hotPaths() + configuredParents,
            minOf(capacity, NATIVE_WATCH_BUDGET), ::canPollShared,
        )
        return WatchSelection(candidates, dirs)
    }

    /** 在跑的辅助进程覆盖的正是此刻会选出的那份清单。 */
    private fun watchListUnchangedLocked(): Boolean {
        // fanotify 的清单是挂载点，与逐目录清单不可比；在跑就说明覆盖没变。
        if (fanWatcherActive) return rootProc?.isAlive == true
        val capacity = watchCapacity ?: return false
        if (rootProc?.isAlive != true) return false
        val dirs = selectWatchDirs(capacity).dirs
        return dirs.isNotEmpty() && installedNativePaths == dirs.toHashSet()
    }

    /** 短锁只摘除已发布资源；所有可阻塞清理均在 lifecycle executor 锁外。 */
    private fun cleanupPublishedResources(
        requestGeneration: Long,
        stopRequest: Boolean,
        cleanupBackendOverride: WatcherHelperBackend? = null,
    ): WatcherCleanupResult {
        val detached = synchronized(lifecycleLock) {
            val p = rootProc
            val obs = mediaObserver
            rootProc = null
            rootProcGeneration = 0L
            installedNativePaths = emptySet()
            mediaObserver = null
            fallbackPoll?.cancel(false)
            fallbackPoll = null
            watchedDirCount = 0
            fanWatcherActive = false
            p to obs
        }
        detached.second?.let {
            runCatching { context.contentResolver.unregisterContentObserver(it) }
        }
        detached.first?.let { runCatching { it.destroy() } }
        // 新 owner 在启动前也执行一次，收敛旧 stop 只 destroy(su) 留下的孤儿 helper。
        val target = claimGlobalCleanup(this, requestGeneration, stopRequest)
            ?: return WatcherCleanupResult(required = false, succeeded = true)
        val effectiveTarget = target.copy(backend = effectiveWatcherCleanupBackend(
            target.backend,
            cleanupBackendOverride,
        ))
        val succeeded = killNativeHelpers(effectiveTarget)
        if (shouldKeepCleanupPending(
                WatcherCleanupResult(required = true, succeeded = succeeded)
            )
        ) {
            restoreCleanupNeeded(target)
            Log.e(TAG, "native helper cleanup failed via ${effectiveTarget.backend}; " +
                    "cleanup remains pending")
        } else {
            clearPersistedHelperIfMatches(target.identityPattern)
        }
        return WatcherCleanupResult(required = true, succeeded = succeeded)
    }

    private fun cleanupProcess(
        process: Process,
        requestGeneration: Long,
        allowGlobalPkill: Boolean,
        stopRequest: Boolean = false,
    ) {
        runCatching { process.destroy() }
        if (allowGlobalPkill) {
            val target = claimGlobalCleanup(this, requestGeneration, stopRequest)
            if (target != null && !killNativeHelpers(target)) {
                restoreCleanupNeeded(target)
                Log.e(TAG, "native helper cleanup failed via ${target.backend}; " +
                        "cleanup remains pending")
            } else if (target != null) {
                clearPersistedHelperIfMatches(target.identityPattern)
            }
        }
    }

    private fun killNativeHelpers(target: WatcherCleanupTarget): Boolean {
        // executor 串行保证 pkill 时继任者还未启动。
        val command = nativeHelperPkillCommand(target.identityPattern)
        val codes = requiredCleanupBackends(target.backend).map { route ->
            when (route) {
                WatcherHelperBackend.SU ->
                    runCatching { SuShell.run(command, 5000).code }
                        .getOrDefault(-1)
                WatcherHelperBackend.SHIZUKU ->
                    runCatching { ShizukuShell.run(command, 5000).code }
                        .getOrDefault(-1)
                WatcherHelperBackend.UNKNOWN -> -1 // requiredCleanupBackends never emits UNKNOWN
            }
        }
        val safe = isNativeHelperCleanupSafe(codes)
        if (!safe) Log.e(TAG, "pkill cleanup uncertain via ${target.backend}: rc=$codes")
        return safe
    }

    /** App 进程被杀后从包私有持久记录恢复 helper 身份；失败不完成 preflight。 */
    private fun cleanupCrossProcessOrphanIfNeeded(
        backend: WatcherHelperBackend,
    ): WatcherCleanupResult {
        val hasPersistedState = hasPersistedHelperState()
        val persisted = readPersistedHelper()
        if (hasPersistedState && persisted == null) {
            Log.e(TAG, "persisted native helper identity is incomplete/unsafe")
            return WatcherCleanupResult(required = true, succeeded = false)
        }
        val preflightIdentity = persisted?.identityPattern
            ?: nativeHelperPackageWideIdentityPattern()
        if (persisted == null && !needsOrphanPreflight(preflightIdentity)) {
            return WatcherCleanupResult(required = false, succeeded = true)
        }
        val target = WatcherCleanupTarget(
            backend = backend,
            identityPattern = preflightIdentity,
        )
        val succeeded = when (watcherPreflightMethod(persisted?.backend, backend)) {
            WatcherPreflightMethod.DIRECT_PKILL -> killNativeHelpers(target)
            WatcherPreflightMethod.SHIZUKU_VERIFY_THEN_PKILL -> {
                val visibility = verifyAndCleanupViaShizuku(target.identityPattern)
                Log.i(TAG, "Shizuku native orphan verification: $visibility")
                watcherCleanupFromVisibility(visibility).succeeded
            }
            WatcherPreflightMethod.FAIL_CLOSED -> false
        }
        if (succeeded) {
            persisted?.let { clearPersistedHelperIfMatches(it.identityPattern) }
            markOrphanPreflightDone(preflightIdentity)
            markOrphanPreflightDone(nativeHelperPackageWideIdentityPattern())
            Log.i(TAG, "native orphan preflight complete via $backend" +
                    (persisted?.let { " (recorded=${it.backend})" } ?: ""))
        } else {
            Log.e(TAG, "native orphan preflight remains pending via $backend" +
                    (persisted?.let { " (recorded=${it.backend})" } ?: ""))
        }
        return WatcherCleanupResult(required = true, succeeded = succeeded)
    }

    private fun verifyAndCleanupViaShizuku(
        identityPattern: String,
    ): WatcherVisibilityCleanupResult {
        fun inspect(): WatcherPidVisibility {
            fun probe(comm: String): PidofProbe {
                val command = nativeHelperPidofCommand(comm)
                    ?: return PidofProbe(PidofProbeKind.UNVERIFIABLE)
                val result = runCatching {
                    ShizukuShell.run(command, 5000)
                }.getOrNull() ?: return PidofProbe(PidofProbeKind.UNVERIFIABLE)
                return parsePidofProbe(result.code, result.out)
            }

            val probeOrder = nativeHelperPidofProbeOrder()
            val legacy = probe(probeOrder[0])
            val named = probe(probeOrder[1])
            val candidates = combinePidofCandidates(named, legacy)
                ?: return WatcherPidVisibility.UNVERIFIABLE
            if (candidates.isEmpty()) return WatcherPidVisibility.ABSENT

            var viewFileFound = false
            for (pid in candidates) {
                val readlinkCommand = nativeHelperReadlinkCommand(pid)
                    ?: return WatcherPidVisibility.UNVERIFIABLE
                val resolved = runCatching {
                    ShizukuShell.run(readlinkCommand, 5000)
                }.getOrNull() ?: return WatcherPidVisibility.UNVERIFIABLE
                if (!resolved.ok) return WatcherPidVisibility.UNVERIFIABLE
                when (classifyResolvedHelperPath(resolved.out, identityPattern)) {
                    ResolvedHelperIdentity.VIEWFILE -> {
                        // Current rename operations intentionally keep the legacy comm.
                        // Only an argc=1 legacy process is an old watcher candidate.
                        if (pid in legacy.pids && pid !in named.pids) {
                            val cmdlineCommand = nativeHelperCmdlineCommand(pid)
                                ?: return WatcherPidVisibility.UNVERIFIABLE
                            val cmdline = runCatching {
                                ShizukuShell.run(cmdlineCommand, 5000)
                            }.getOrNull() ?: return WatcherPidVisibility.UNVERIFIABLE
                            if (!cmdline.ok) return WatcherPidVisibility.UNVERIFIABLE
                            when (classifyLegacyHelperCmdline(cmdline.out)) {
                                LegacyHelperMode.WATCH -> viewFileFound = true
                                LegacyHelperMode.RENAME -> Unit
                                LegacyHelperMode.UNVERIFIABLE ->
                                    return WatcherPidVisibility.UNVERIFIABLE
                            }
                        } else {
                            viewFileFound = true
                        }
                    }
                    ResolvedHelperIdentity.OTHER_PACKAGE -> Unit
                    ResolvedHelperIdentity.UNVERIFIABLE ->
                        return WatcherPidVisibility.UNVERIFIABLE
                }
            }
            return if (viewFileFound) WatcherPidVisibility.VIEWFILE
                else WatcherPidVisibility.ABSENT
        }

        when (inspect()) {
            WatcherPidVisibility.ABSENT -> return WatcherVisibilityCleanupResult.ABSENT
            WatcherPidVisibility.UNVERIFIABLE ->
                return WatcherVisibilityCleanupResult.UNVERIFIABLE
            WatcherPidVisibility.VIEWFILE -> Unit
        }
        // Never kill by the legacy generic comm. The package-wide argv identity is anchored
        // to com.viewfile.viewfile and cannot target another app with the same basename.
        val killed = killNativeHelpers(
            WatcherCleanupTarget(
                WatcherHelperBackend.SHIZUKU,
                nativeHelperPackageWideIdentityPattern(),
            ))
        if (!killed) return WatcherVisibilityCleanupResult.UNVERIFIABLE
        // rc=0 alone is insufficient across uid boundaries: both comm identities must be
        // probed again and any remaining generic pid must still be attributable by /proc/exe.
        return when (inspect()) {
            WatcherPidVisibility.ABSENT -> WatcherVisibilityCleanupResult.CLEARED
            else -> WatcherVisibilityCleanupResult.UNVERIFIABLE
        }
    }

    private fun helperPrefs() = context.getSharedPreferences(
        HELPER_STATE_PREFS,
        Context.MODE_PRIVATE,
    )

    private fun persistHelperPending(
        backend: WatcherHelperBackend,
        helperPath: String,
    ): Boolean = helperPrefs().edit()
        .putString(PREF_BACKEND, backend.name)
        .putString(PREF_HELPER_PATH, helperPath)
        .commit()

    private fun readPersistedHelper(): WatcherCleanupTarget? {
        val prefs = helperPrefs()
        val backend = prefs.getString(PREF_BACKEND, null)?.let {
            runCatching { WatcherHelperBackend.valueOf(it) }.getOrNull()
        } ?: return null
        val helperPath = prefs.getString(PREF_HELPER_PATH, null) ?: return null
        val identity = nativeHelperIdentityPattern(helperPath) ?: return null
        return WatcherCleanupTarget(backend, identity)
    }

    private fun hasPersistedHelperState(): Boolean {
        val prefs = helperPrefs()
        return prefs.contains(PREF_BACKEND) || prefs.contains(PREF_HELPER_PATH)
    }

    private fun clearPersistedHelperIfMatches(identityPattern: String) {
        val recorded = readPersistedHelper() ?: return
        if (recorded.identityPattern != identityPattern) return
        if (!helperPrefs().edit().clear().commit()) {
            // A stale record only causes a safe redundant preflight after restart.
            Log.w(TAG, "native helper cleanup succeeded but persisted record clear failed")
        }
    }

    private fun isDesired(requestGeneration: Long, requireRoot: Boolean): Boolean =
        isCurrentOwner(this, requestGeneration) &&
                synchronized(lifecycleLock) { isDesiredLocked(requestGeneration, requireRoot) }

    private fun isDesiredLocked(requestGeneration: Long, requireRoot: Boolean): Boolean =
        isWatcherRequestCurrent(
            WatcherDesiredState(running, generation, rootMode),
            requestGeneration,
            requireRoot,
        )

    private fun runStop(requestGeneration: Long, ownsGlobalStop: Boolean) {
        val currentStop = synchronized(lifecycleLock) {
            !running && generation == requestGeneration
        }
        if (!currentStop) return
        cleanupPublishedResources(requestGeneration, stopRequest = ownsGlobalStop)
        Log.i(TAG, "watcher stopped (generation=$requestGeneration)")
    }

    fun stop() {
        enqueueStop(this, prepare = { ticket ->
            synchronized(lifecycleLock) {
                if (!running) false else {
                    running = false
                    generation = ticket
                    dirtySession++
                    handler.post { clearDirtyOnHandler() }
                    true
                }
            }
        }) { ticket, ownsGlobalStop -> runStop(ticket, ownsGlobalStop) }
    }

    private fun markDirty(directory: String?) {
        val eventSession = synchronized(lifecycleLock) {
            if (!running) return
            dirtySession
        }
        handler.post { markDirtyOnHandler(directory, eventSession) }
    }

    private fun markDirtyOnHandler(directory: String?, eventSession: Long) {
        if (!running || dirtySession != eventSession) return
        // Reuse the already-posted handler callback: no per-event executor task or sync.
        onDirtyActivity(WatcherDirtyActivity(activitySourceId, SystemClock.elapsedRealtime()))
        dirtyAccumulator.add(directory)
        if (firstDirtyAt == 0L) firstDirtyAt = System.currentTimeMillis()
        val existing = dirtyRunnable
        if (existing == null) {
            val nr = object : Runnable {
                override fun run() {
                    if (dirtyRunnable === this) dirtyRunnable = null
                    firstDirtyAt = 0L
                    dispatchDirty(eventSession)
                }
            }
            dirtyRunnable = nr
            handler.postDelayed(nr, if (lowLatency()) 250L else WATCHER_DISPATCH_QUIET_MS)
        } else if (System.currentTimeMillis() - firstDirtyAt >= MAX_DELAY_MS) {
            handler.removeCallbacks(existing)
            dirtyRunnable = null
            firstDirtyAt = 0L
            dispatchDirty(eventSession)
        }
    }

    private fun clearDirtyOnHandler() {
        dirtyRunnable?.let(handler::removeCallbacks)
        dirtyRunnable = null
        firstDirtyAt = 0L
        dirtyAccumulator.take()
    }

    private fun dispatchDirty(eventSession: Long) {
        var shouldDispatch = false
        val scope = synchronized(lifecycleLock) {
            if (running && dirtySession == eventSession) {
                shouldDispatch = true
                dirtyAccumulator.take()
            } else {
                dirtyAccumulator.take()
                null
            }
        }
        if (shouldDispatch) onDirty(scope) // callback intentionally outside lifecycleLock
    }
}
