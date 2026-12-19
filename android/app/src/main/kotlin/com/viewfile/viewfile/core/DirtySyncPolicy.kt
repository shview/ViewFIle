package com.viewfile.viewfile.core

internal const val MAX_DIRTY_SYNC_SCOPE = 256
/** 特权区一次调用能列一批目录（SyncScanner.PRIVILEGED_BATCH_SIZE），精确重列的上限可以比共享区宽。 */
internal const val MAX_PRIVILEGED_DIRTY_SYNC_SCOPE = 1024
internal const val MAX_SCOPED_ROOT_SHELL_CALLS = 16
internal const val WATCHER_DISPATCH_QUIET_MS = 650L
internal const val WATCHER_SETTLE_QUIET_MS = 2500L

/** 特权区全量发现要把所有目录走一遍（七万多个目录约 20 秒），两次之间至少隔这么久。 */
internal const val FULL_PRIVILEGED_WALK_MIN_INTERVAL_MS = 5 * 60_000L
/** 刷新监听清单要重启 root 辅助进程：固定去抖之外，两次刷新至少隔这么久。 */
internal const val WATCHER_REFRESH_DEBOUNCE_MS = 750L
internal const val WATCHER_REFRESH_MIN_INTERVAL_MS = 30_000L
/** 同步提交后到重建内存索引之间等多久：上一次重建越慢，越值得多攒一会儿。 */
internal const val SYNC_RELOAD_MIN_DELAY_MS = 600L
internal const val SYNC_RELOAD_MAX_DELAY_MS = 5_000L

/** 距离上一次（[lastAt] 为 null 表示还没做过）满 [minIntervalMs] 还要等多久。 */
internal fun throttleWaitMs(lastAt: Long?, minIntervalMs: Long, now: Long): Long =
    if (lastAt == null) 0L else (lastAt + minIntervalMs - now).coerceAtLeast(0L)

internal fun fullPrivilegedWalkWaitMs(lastCompletedAt: Long?, now: Long): Long =
    throttleWaitMs(lastCompletedAt, FULL_PRIVILEGED_WALK_MIN_INTERVAL_MS, now)

internal fun watcherRefreshDelayMs(lastRefreshAt: Long?, now: Long): Long =
    maxOf(WATCHER_REFRESH_DEBOUNCE_MS,
        throttleWaitMs(lastRefreshAt, WATCHER_REFRESH_MIN_INTERVAL_MS, now))

internal fun syncReloadDelayMs(lastReloadMs: Long): Long =
    (lastReloadMs * 2).coerceIn(SYNC_RELOAD_MIN_DELAY_MS, SYNC_RELOAD_MAX_DELAY_MS)

data class WatcherDirtyActivity(val sourceId: Long, val atElapsedMs: Long)

internal fun watcherQuietRemainingMs(lastActivityAt: Long, now: Long): Long =
    (lastActivityAt + WATCHER_SETTLE_QUIET_MS - now).coerceAtLeast(0L)

internal fun acceptWatcherActivityAt(
    activeSource: Long,
    signalSource: Long,
    previousAt: Long,
    signalAt: Long,
): Long? = if (activeSource == signalSource) maxOf(previousAt, signalAt) else null

/** null is full scope and dominates; bounded union prevents an unbounded retained settle set. */
internal fun mergeWatcherScopes(
    first: Set<String>?,
    second: Set<String>?,
    cap: Int = MAX_DIRTY_SYNC_SCOPE,
): Set<String>? {
    if (first == null || second == null) return null
    val merged = LinkedHashSet<String>(first.size + second.size)
    merged.addAll(first)
    merged.addAll(second)
    return merged.takeIf { it.size <= cap }
}

enum class WatcherMode { MEDIA, SU, SHIZUKU }

internal fun expectedWatcherMode(
    rootIndex: Boolean,
    rootTier: Boolean,
    shizukuTier: Boolean,
): WatcherMode = when {
    !rootIndex -> WatcherMode.MEDIA
    rootTier -> WatcherMode.SU
    shizukuTier -> WatcherMode.SHIZUKU
    else -> WatcherMode.MEDIA
}

internal fun shouldReuseWatcher(
    running: Boolean,
    watchedDirCount: Int,
    actualMode: WatcherMode,
    expectedMode: WatcherMode,
): Boolean = running && watchedDirCount > 0 && actualMode == expectedMode

internal data class DirtyScopePlan(
    val full: Boolean,
    val requestedCount: Int,
    val targets: List<String>,
)

/** Normalize display paths, de-duplicate exact events, then add each parent for self-delete. */
internal fun planDirtyScope(
    dirtyDirectories: Set<String>?,
    cap: Int = MAX_DIRTY_SYNC_SCOPE,
): DirtyScopePlan {
    if (dirtyDirectories == null) return DirtyScopePlan(true, 0, emptyList())
    val normalized = dirtyDirectories.asSequence()
        .map { normalizeDirtyPath(it) }
        .filter { it.isNotEmpty() }
        .distinct()
        .sortedWith(compareBy<String> { it.length }.thenBy { it })
        .toList()
    if (normalized.isEmpty() || normalized.size > cap) {
        return DirtyScopePlan(true, normalized.size, emptyList())
    }
    val targets = LinkedHashSet<String>()
    // Do not drop a dirty descendant merely because its ancestor is also dirty: scoped
    // reconciliation is direct-children-only, so both levels carry distinct information.
    for (path in normalized) {
        dirtyParent(path)?.let(targets::add)
        targets.add(path)
    }
    if (targets.size > cap) return DirtyScopePlan(true, normalized.size, emptyList())
    return DirtyScopePlan(false, normalized.size,
        targets.sortedWith(compareBy<String> { it.length }.thenBy { it }))
}

internal fun normalizeDirtyPath(path: String): String {
    val trimmed = path.trimStart().replace(Regex("/+"), "/").trimEnd('/')
    return if (trimmed.isEmpty()) "/" else trimmed
}

internal fun normalizeIndexedDirectory(path: String): String {
    val normalized = normalizeDirtyPath(path)
    if (normalized == "/sdcard" || normalized.startsWith("/sdcard/")) {
        return RootScanner.FUSE_SDCARD + normalized.substring("/sdcard".length)
    }
    return RootScanner.toDisplay(normalized)
}

internal fun dirtyParent(path: String): String? {
    if (path == "/") return null
    return path.substringBeforeLast('/').ifEmpty { "/" }
}

internal fun dirtyTargetsInArea(targets: List<String>, area: String): List<String> =
    targets.filter { it == area || it.startsWith("$area/") }

internal fun allDirtyTargetsRouted(targets: Collection<String>, roots: Collection<String>): Boolean {
    val routed = targets.filter { path ->
        roots.any { root -> path == root || path.startsWith("$root/") }
    }
    return targets.all { path ->
        path in routed || routed.any { child -> child.startsWith("$path/") }
    }
}

internal fun shouldEscalateScopedRoot(targetCount: Int): Boolean =
    targetCount > MAX_SCOPED_ROOT_SHELL_CALLS

internal class ScopedRootCallBudget(
    private val maximum: Int = MAX_SCOPED_ROOT_SHELL_CALLS,
) {
    private var used = 0
    fun tryAcquire(): Boolean {
        if (used >= maximum) return false
        used++
        return true
    }
    internal fun usedCalls(): Int = used
}

internal fun isSyncScopeComplete(
    traversalCompleted: Boolean,
    fuseOk: Boolean,
    rootProcessing: Collection<Boolean>,
): Boolean = traversalCompleted && fuseOk && rootProcessing.all { it }

internal fun shouldGuardScopedRelist(missingChildren: Int, knownChildren: Int): Boolean =
    missingChildren > 2000 ||
        (knownChildren >= 20 && missingChildren > knownChildren / 5)

internal data class ScopedChildDelta(
    val added: Set<String>,
    val removed: Set<String>,
)

internal fun planScopedChildDelta(
    knownChildren: Set<String>,
    actualChildren: Set<String>,
): ScopedChildDelta = ScopedChildDelta(
    added = actualChildren - knownChildren,
    removed = knownChildren - actualChildren,
)

/** Main-thread-owned bounded accumulator. null is the sticky full-sync marker. */
internal class DirtyScopeAccumulator(
    private val cap: Int = MAX_DIRTY_SYNC_SCOPE,
) {
    private val paths = LinkedHashSet<String>()
    private var full = false

    fun add(path: String?) {
        if (full) return
        if (path == null) {
            full = true
            paths.clear()
            return
        }
        paths.add(path)
        if (paths.size > cap) {
            full = true
            paths.clear()
        }
    }

    fun take(): Set<String>? {
        val result = if (full) null else paths.toSet()
        full = false
        paths.clear()
        return result
    }

    internal fun retainedPathCount(): Int = paths.size
    internal fun requiresFull(): Boolean = full
}

internal data class WatcherSyncLaunch(
    val dirtyDirectories: Set<String>?,
    val recoveryAttempt: Boolean,
    val cause: WatcherSyncCause = WatcherSyncCause.EVENT,
    val settleCoalesced: Boolean = false,
    val settleCancelled: Boolean = false,
    val settleDeferredByActivity: Int = 0,
    val quietAgeMs: Long = 0L,
    val quietRemainingMs: Long = 0L,
    val exactBeforeFull: Set<String> = emptySet(),
)

internal enum class WatcherSyncCause { EVENT, TRAILING, RECOVERY, SETTLE }

/**
 * Single-flight watcher-sync coalescer. Full scope dominates dirty paths.
 * A failed scoped run gets exactly one immediate full recovery; failed full
 * remains sticky until a later event/lifecycle/manual kick, never busy-loops.
 */
internal class WatcherSyncCoalescer(
    /** 超过上限的精确范围退成全量；特权区批量列举便宜，上限比共享区宽。 */
    private val cap: Int = MAX_DIRTY_SYNC_SCOPE,
) {
    private var running = false
    private var pending = false
    private var pendingFull = false
    private val pendingDirty = LinkedHashSet<String>()

    fun submit(
        dirtyDirectories: Set<String>?,
        allowLaunch: Boolean = true,
        cause: WatcherSyncCause = WatcherSyncCause.EVENT,
        settleCoalesced: Boolean = false,
        settleCancelled: Boolean = false,
        settleDeferredByActivity: Int = 0,
        quietAgeMs: Long = 0L,
        quietRemainingMs: Long = 0L,
    ): WatcherSyncLaunch? {
        merge(dirtyDirectories)
        return if (running || !allowLaunch) null else take(
            recoveryAttempt = false, cause = cause, settleCoalesced = settleCoalesced,
            settleCancelled = settleCancelled,
            settleDeferredByActivity = settleDeferredByActivity,
            quietAgeMs = quietAgeMs,
            quietRemainingMs = quietRemainingMs)
    }

    fun complete(
        launch: WatcherSyncLaunch,
        successfulAndComplete: Boolean,
        allowTrailing: Boolean,
        yieldedForExact: Boolean = false,
    ): WatcherSyncLaunch? {
        check(running)
        running = false
        if (!successfulAndComplete) {
            if (!yieldedForExact) merge(launch.dirtyDirectories ?: launch.exactBeforeFull)
            merge(null)
        }
        if (!allowTrailing) return null
        if (yieldedForExact && pendingDirty.isNotEmpty()) {
            // The interrupted full walk is still necessary. The exact paths run first.
            return take(recoveryAttempt = false, cause = WatcherSyncCause.TRAILING)
        }
        if (!successfulAndComplete &&
            (launch.recoveryAttempt || launch.dirtyDirectories == null)
        ) return null
        return take(
            recoveryAttempt = !successfulAndComplete,
            cause = if (successfulAndComplete) WatcherSyncCause.TRAILING
                else WatcherSyncCause.RECOVERY,
        )
    }

    /** Retry sticky work after a later lifecycle/manual/event trigger. */
    fun kick(): WatcherSyncLaunch? = if (running) null else take(
        recoveryAttempt = false, cause = WatcherSyncCause.EVENT)

    private fun merge(dirtyDirectories: Set<String>?) {
        pending = true
        if (dirtyDirectories == null) {
            pendingFull = true
        } else {
            pendingDirty.addAll(dirtyDirectories)
            while (pendingDirty.size > cap) {
                pendingFull = true
                pendingDirty.remove(pendingDirty.first())
            }
        }
    }

    private fun take(
        recoveryAttempt: Boolean,
        cause: WatcherSyncCause,
        settleCoalesced: Boolean = false,
        settleCancelled: Boolean = false,
        settleDeferredByActivity: Int = 0,
        quietAgeMs: Long = 0L,
        quietRemainingMs: Long = 0L,
    ): WatcherSyncLaunch? {
        if (!pending) return null
        val exact = pendingDirty.toSet()
        val scope = if (pendingFull) null else exact
        val exactBeforeFull = if (pendingFull) exact else emptySet()
        pending = false
        pendingFull = false
        pendingDirty.clear()
        running = true
        return WatcherSyncLaunch(
            scope, recoveryAttempt, cause, settleCoalesced, settleCancelled,
            settleDeferredByActivity, quietAgeMs, quietRemainingMs, exactBeforeFull)
    }

    internal fun isRunning(): Boolean = running
    internal fun hasPendingFull(): Boolean = pending && pendingFull
    internal fun hasPendingExact(): Boolean = pendingDirty.isNotEmpty()

    /** 诊断用：精确待办队列里还有多少个目录。 */
    internal fun pendingExactCount(): Int = pendingDirty.size
}

internal data class RoutedWatcherSync<C>(
    val launch: WatcherSyncLaunch,
    val config: C,
)

internal data class RoutedWatcherSyncCompletion<C>(
    val notifyConfig: C?,
    val trailing: RoutedWatcherSync<C>?,
)

/** 固定去抖之外的最短间隔；放行时记下时间。 */
internal class WatcherRefreshThrottle(private val minIntervalMs: Long) {
    private var lastRefreshAt: Long? = null

    fun delayMs(now: Long): Long = maxOf(WATCHER_REFRESH_DEBOUNCE_MS,
        throttleWaitMs(lastRefreshAt, minIntervalMs, now))

    fun refreshed(now: Long) {
        lastRefreshAt = now
    }
}

/** Binds every newly launched scope to the latest foreground configuration. */
internal class WatcherSyncConfigRouter<C>(cap: Int = MAX_DIRTY_SYNC_SCOPE) {
    private val coalescer = WatcherSyncCoalescer(cap)
    private var config: C? = null
    private var desiredForeground = false

    fun updateConfig(config: C?, desiredForeground: Boolean): RoutedWatcherSync<C>? {
        this.config = config
        this.desiredForeground = desiredForeground
        return kick()
    }

    /** [allowLaunch] 为 false 时只登记待办：留给稍后的 [kick]。 */
    fun offer(
        dirtyDirectories: Set<String>?,
        allowLaunch: Boolean = true,
        cause: WatcherSyncCause = WatcherSyncCause.EVENT,
        settleCoalesced: Boolean = false,
        settleCancelled: Boolean = false,
        settleDeferredByActivity: Int = 0,
        quietAgeMs: Long = 0L,
        quietRemainingMs: Long = 0L,
    ): RoutedWatcherSync<C>? {
        val current = config
        val launch = coalescer.submit(
            dirtyDirectories,
            allowLaunch = allowLaunch && desiredForeground && current != null,
            cause = cause,
            settleCoalesced = settleCoalesced,
            settleCancelled = settleCancelled,
            settleDeferredByActivity = settleDeferredByActivity,
            quietAgeMs = quietAgeMs,
            quietRemainingMs = quietRemainingMs,
        ) ?: return null
        return RoutedWatcherSync(launch, current!!)
    }

    fun complete(
        work: RoutedWatcherSync<C>,
        successfulAndComplete: Boolean,
        allowTrailing: Boolean,
        yieldedForExact: Boolean = false,
    ): RoutedWatcherSyncCompletion<C> {
        val current = config.takeIf { desiredForeground }
        val next = coalescer.complete(
            work.launch,
            successfulAndComplete,
            allowTrailing = allowTrailing && current != null,
            yieldedForExact = yieldedForExact,
        )
        return RoutedWatcherSyncCompletion(
            notifyConfig = current,
            trailing = if (next == null || current == null) null
                else RoutedWatcherSync(next, current),
        )
    }

    fun hasPendingExact(): Boolean = coalescer.hasPendingExact()

    /** 诊断用：精确待办队列长度。 */
    fun pendingExactCount(): Int = coalescer.pendingExactCount()

    /** 当前前台配置；不在前台时为 null，同步结果不该再回给过期的界面。 */
    fun notifyConfig(): C? = config.takeIf { desiredForeground }

    fun kick(): RoutedWatcherSync<C>? {
        val current = config
        if (!desiredForeground || current == null) return null
        val launch = coalescer.kick() ?: return null
        return RoutedWatcherSync(launch, current)
    }
}

internal data class WatcherForegroundState(
    val latestIntent: Long = Long.MIN_VALUE,
    val desiredForeground: Boolean = false,
    val ensuredIntent: Long = Long.MIN_VALUE,
)

internal data class WatcherForegroundTransition(
    val state: WatcherForegroundState,
    val accepted: Boolean,
    val ensureWatcher: Boolean,
    val stopWatcher: Boolean,
)

/** Monotonic lifecycle ids make delivery reordering latest-intent-wins. */
internal fun applyWatcherForegroundIntent(
    state: WatcherForegroundState,
    intent: Long,
    foreground: Boolean,
): WatcherForegroundTransition {
    if (intent < state.latestIntent) {
        return WatcherForegroundTransition(state, false, false, false)
    }
    if (foreground) {
        val ensure = !state.desiredForeground || state.ensuredIntent != intent
        return WatcherForegroundTransition(
            state.copy(latestIntent = intent, desiredForeground = true,
                ensuredIntent = if (ensure) intent else state.ensuredIntent),
            true, ensure, false,
        )
    }
    val stop = state.desiredForeground || intent > state.latestIntent
    return WatcherForegroundTransition(
        state.copy(latestIntent = intent, desiredForeground = false),
        true, false, stop,
    )
}
