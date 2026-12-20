package com.viewfile.viewfile.core

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.os.SystemClock
import android.util.Log
import java.io.File
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * scanExec 串行提交活动索引写入，读盘和候选库构建各用独立队列。
 * searchExec 只读取已发布的内存快照。
 */
/** 搜索结果排序键里，「相关度」表示不重排：`queryResult` 出结果时已经是相关度序。 */
internal fun shouldSortByQueryKey(sortKey: String): Boolean = sortKey != SORT_RELEVANCE

/** 与 Dart 侧 `_sortKey` 的取值约定一致；不认识的值会落到「不重排」（相关性序）。 */
internal const val SORT_RELEVANCE = "relevance"
object Engine {
    enum class State { IDLE, SCANNING, SYNCING, READY }

    @Volatile var state = State.IDLE
        private set
    @Volatile var lastScan: Result? = null

    /** 最近一次全量扫描里列不出内容的目录数；这些目录不在索引里。 */
    @Volatile var lastScanUnreadableDirs = 0
        private set
    @Volatile var lastScanAt = 0L
        private set
    @Volatile var loadMs = 0L
        private set
    @Volatile var rootGranted = false
        private set
    @Volatile var lastScanFailureRetainedOldIndex = true
        private set

    class Result(val files: Int, val dirs: Int, val elapsedMs: Long, val withRoot: Boolean)

    val index = SearchIndex()

    private lateinit var appContext: Context
    private val scanExec = Executors.newSingleThreadExecutor { r -> Thread(r, "vf-scan") }
    private val searchExec = Executors.newSingleThreadExecutor { r -> Thread(r, "vf-search") }
    private val browseExec = Executors.newSingleThreadExecutor { r -> Thread(r, "vf-browse") }
    private val buildExec = Executors.newSingleThreadExecutor { r -> Thread(r, "vf-build") }
    private val sharedProbeExec = Executors.newSingleThreadExecutor { r -> Thread(r, "vf-sync-shared") }
    private val sharedDirtyGeneration = AtomicLong()
    private val privilegedProbeExec = Executors.newSingleThreadExecutor { r -> Thread(r, "vf-sync-root") }
    private val activeGeneration = AtomicLong()
    private val operationSequence = AtomicLong()
    private val syncCount = AtomicInteger()

    // 诊断用：累计执行过多少次同步、上一次的耗时与所在 lane（都只写这些只读字段）。
    private val syncTotal = AtomicInteger()
    @Volatile private var lastSyncMs = 0L
    @Volatile private var lastSyncLane = ""
    @Volatile private var lastSyncComplete = true
    private val hintLock = Any()
    private var hintSequence = 0L
    private var hintFloor = 0L
    private val recentHints = LinkedHashMap<String, Long>()
    private val indexRevision = AtomicLong()
    private var publishedGeneration = 0L
    private var publishedScopeUsable = false
    private var publishedHasScanConfig = false
    private val desktopEpochPrefix by lazy { UUID.randomUUID().toString().replace("-", "") }
    private var desktopFeed: DesktopIndexFeed? = null
    private var desktopClock = 0L
    private var desktopCapture: DesktopDbCapture? = null // scanExec only
    private var desktopCaptureFailed: SQLiteDatabase? = null // scanExec only
    private var desktopExportRevision: Long? = null
    private val publicationListeners = CopyOnWriteArrayList<(Map<String, Any?>) -> Unit>()

    fun addIndexPublicationListener(listener: (Map<String, Any?>) -> Unit) {
        publicationListeners.addIfAbsent(listener)
    }

    fun removeIndexPublicationListener(listener: (Map<String, Any?>) -> Unit) {
        publicationListeners.remove(listener)
    }

    private fun publish(prepared: SearchIndex.Snapshot, reason: String): Int {
        val entries: Int
        val revision: Long
        val generation = activeGeneration.get()
        val captureAvailable = if (desktopWatching) ensureDesktopCapture() else false
        synchronized(sessionLock) {
            entries = index.publish(prepared)
            sessions.clear()
            publishedGeneration = generation
            publishedScopeUsable = activeIndexConfig.usableScope
            publishedHasScanConfig = activeIndexConfig.fingerprint != null
            revision = indexRevision.incrementAndGet()
            desktopFeed?.publish(desktopEpoch(), prepared, publishedScopeUsable,
                publishedHasScanConfig, captureAvailable)
            sessionLock.notifyAll()
        }
        notifyPublished(entries, revision, reason)
        return entries
    }

    private fun notifyPublished(entries: Int, revision: Long, reason: String) {
        val event = mapOf("type" to "indexPublished", "revision" to revision,
            "entries" to entries, "reason" to reason)
        Log.i("ViewFile/Scan", "index published revision=$revision entries=$entries reason=$reason")
        for (listener in publicationListeners) {
            runCatching { listener(event) }.onFailure { Log.w("ViewFile/Scan", "index listener failed", it) }
        }
    }

    /**
     * 同步事务提交后把变更直接塞进内存索引（scanExec 上执行）。成功时索引就是最新的，
     * 不需要再整份重建；失败（超阈值、定位不到父行、增量表达不了）才置脏，
     * 等消费者真正要读的时候折叠一次。返回 false 表示这次没吃下，调用方据此置脏。
     */
    private fun applyIndexDelta(delta: IndexDelta): Boolean {
        val applied = runCatching { index.applyDelta(delta) }
            .onFailure { Log.w("ViewFile/Scan", "incremental index apply failed", it) }
            .getOrDefault(false)
        if (!applied) {
            index.markStale()
            scheduleDeferredFold()
            return false
        }
        val revision = indexRevision.incrementAndGet()
        synchronized(sessionLock) { sessionLock.notifyAll() }
        // 这里不能再 publish 一次基线：桌面端拿到新基线就会要求整份 full 帧（44 万行，
        // 好几秒），增量更新本该是毫秒级的。基线里的 Snapshot 是 append-only 的同一个对象，
        // 之后真要 full 帧时读到的仍是最新行；逐行的变化由 publishDesktopCommit 的
        // feed.committed 交给桌面端（见 SyncScanner 的 onChanged）。
        // 也不在这里发 indexPublished：增量是按目录一批批来的，逐批发事件会把界面刷成风暴，
        // 整个同步结束时统一发一次（见 syncAsyncInternal 的 whenComplete）。
        return true
    }

    private fun desktopEpoch() = desktopEpochPrefix + publishedGeneration.toString(16).padStart(16, '0')

    /**
     * 界面上的文件操作（重命名 / 移动 / 删除）改完库之后调用：把这次真正改到的行作为
     * 增量塞进内存索引，和同步走同一条路（scanExec 上串行，失败就置脏等折叠）。
     *
     * 调用方只负责把「改到了哪些行」整理成 [IndexDelta]（见 `FileOpsDelta`）；
     * 这里只保证不留下半套数据：吃不下就 `markStale()` + 延迟折叠。
     */
    internal fun applyFileOpsDelta(delta: IndexDelta, what: String) {
        if (delta.isEmpty()) return
        scanExec.execute {
            val applied = runCatching { index.applyDelta(delta) }
                .onFailure { Log.w("ViewFile/Ops", "$what: incremental index apply failed", it) }
                .getOrDefault(false)
            if (!applied) {
                index.markStale()
                scheduleDeferredFold()
                Log.i("ViewFile/Ops", "$what: delta refused (${delta.changeCount()} changes), folded later")
                return@execute
            }
            indexRevision.incrementAndGet()
            synchronized(sessionLock) { sessionLock.notifyAll() }
            // 逐行变化交给桌面端的是数据库触发器那一路（DesktopDbCapture）：
            // 这里只把这次提交的行 drain 出去，绝不再 publish 基线（那会让桌面端整份重拉）。
            publishDesktopCommit()
            Log.i("ViewFile/Ops", "$what: applied ${delta.changeCount()} changes incrementally")
        }
    }

    /** 增量表达不了的界面操作：置脏，等下一次真正要读的时候折叠。 */
    internal fun foldIndexLater(reason: String) {
        index.markStale()
        scheduleDeferredFold()
        Log.i("ViewFile/Ops", "index stale: $reason")
    }

    internal fun withDesktopIndexFrame(
        epoch: String?, revision: Long?, waitMs: Long, send: (DesktopIndexFrame) -> Unit,
    ) {
        // 桌面要的是完整帧：索引脏就先折叠，再取帧（不超过客户端给的等待预算）。
        noteIndexRead()
        ensureFreshForRead(waitMs.coerceIn(0L, 1500L) + 1000L)
        val deadline = SystemClock.elapsedRealtime() + waitMs.coerceIn(0L, 1500L)
        val (frame, refreshBaseline) = synchronized(sessionLock) {
            fun current() = desktopFeed?.frame(epoch, revision) ?: DesktopIndexFrame("waiting", "", 0)
            var ready = current()
            while (ready.mode == "same") {
                val remaining = deadline - SystemClock.elapsedRealtime()
                if (remaining <= 0) break
                sessionLock.wait(remaining)
                ready = current()
            }
            if (ready.rows != null) desktopExportRevision = indexRevision.get()
            ready to (desktopFeed?.shouldRefreshBaseline(ready) == true)
        }
        if (refreshBaseline) scanExec.execute {
            if (reloadRequired) scheduleSyncReload(forceDesktopBaseline = true)
        }
        try {
            // 手机侧只读状态随每个帧下发：桌面端设置页据此显示深度索引/系统分区/紧凑数据库/
            // root/存储权限/监听模式，不需要再加一条查询通道。
            send(frame.copy(settings = desktopSettings()))
        } finally {
            if (frame.rows != null) {
                synchronized(sessionLock) { desktopExportRevision = null }
                scanExec.execute { if (reloadRequired) scheduleSyncReload() }
            }
        }
    }

    private fun ensureDesktopCapture(): Boolean {
        if (desktopCapture?.db === db) return true
        closeDesktopCapture()
        if (desktopCaptureFailed === db) return false
        val capture = DesktopDbCapture(db)
        try {
            capture.install()
        } catch (e: RuntimeException) {
            desktopCaptureFailed = db
            Log.w("ViewFile/Desktop", "Desktop commit tracking unavailable", e)
            return false
        }
        desktopCapture = capture
        desktopCaptureFailed = null
        return true
    }

    private fun closeDesktopCapture() {
        val capture = desktopCapture ?: return
        desktopCapture = null
        runCatching { capture.close() }.onFailure {
            Log.w("ViewFile/Desktop", "Could not remove commit tracking", it)
        }
    }

    /** Called by the index writer after the entry transaction commits. */
    private fun publishDesktopCommit(): Boolean {
        val capture = desktopCapture ?: return false
        if (!desktopWatching) return false
        val start = SystemClock.elapsedRealtime()
        val commit = try {
            capture.drain()
        } catch (e: RuntimeException) {
            Log.w("ViewFile/Desktop", "Could not read committed index changes", e)
            desktopCaptureFailed = db
            closeDesktopCapture()
            null
        }
        if (commit?.rows?.isEmpty() == true) return false
        val revision = synchronized(sessionLock) {
            val feed = desktopFeed ?: return@synchronized null
            val next = if (commit == null) {
                feed.invalidate()
                null
            } else feed.committed(commit.rows, commit.countDelta)
            sessionLock.notifyAll()
            next
        }
        if (revision != null) {
            Log.i("ViewFile/Desktop", "committed revision=$revision rows=${commit?.rows?.size} " +
                "elapsedMs=${SystemClock.elapsedRealtime() - start}")
        }
        return true
    }

    private fun reload(reason: String): Int {
        val start = SystemClock.elapsedRealtime()
        val prepared = index.prepare(db)
        loadMs = SystemClock.elapsedRealtime() - start
        lastSyncReloadMs = loadMs
        return publish(prepared, reason)
    }


    // 主库连接不创建占位库：MainActivity 在注册任何 channel handler 前先调用 init。
    // init 真正幂等，不会关闭仍可能被后台任务使用的现有连接；全量重建时另行换库。
    // 全部 DB mutation 仅在 scanExec 执行。
    @Volatile
    lateinit var db: SQLiteDatabase
        private set

    private data class ActiveIndexConfig(
        val scope: IndexScope,
        val fingerprint: String?,
        val usableScope: Boolean = true,
    ) {
        val rootEnabled get() = boolean("root")
        val systemPartitions get() = boolean("sys")
        val deepData get() = boolean("deep")
        val tier get() = fingerprint?.substringAfter("tier=", "")?.substringBefore(',')
            ?.let { name -> PrivShell.Tier.entries.firstOrNull { it.name == name } }

        private fun boolean(name: String) =
            fingerprint?.substringAfter("$name=", "")?.substringBefore(',')?.toBooleanStrictOrNull()
    }

    @Volatile private var activeIndexConfig = ActiveIndexConfig(IndexScope.DEFAULT, null)

    @Synchronized
    fun init(ctx: Context) {
        if (this::db.isInitialized) return
        appContext = ctx.applicationContext
        // 仅在成功返回后 lateinit 才进入 initialized 状态；open 失败可由后续 init 重试。
        val opened = Db.openActiveOrBootstrap(appContext)
        activeIndexConfig = try {
            ActiveIndexConfig(
                IndexScope.fromStorage(Db.getMeta(opened, "index_scope")), Db.getMeta(opened, "scan_cfg"),
            )
        } catch (e: IllegalArgumentException) {
            Log.w("ViewFile/Db", "active index scope is invalid, rebuild required", e)
            Db.resetForRebuild(opened)
            ActiveIndexConfig(IndexScope.DEFAULT, null, usableScope = false)
        }
        db = opened
        val keep = File(opened.path).name
        if (keep != Db.MAIN) {
            runCatching { Db.cleanObsolete(appContext, keep, cleanLegacy = true) }
                .onFailure { Log.w("ViewFile/Db", "index cleanup failed", it) }
        }
    }

    /** APK 中以 lib*.so 名称打包、实际作为可执行 helper 使用的原生程序。 */
    fun nativeHelperPath(): String? = appContext.applicationInfo.nativeLibraryDir
        ?.let { dir -> File(dir, "libvfwatch.so") }
        ?.takeIf { it.exists() }?.absolutePath

    fun refreshRoot(): Boolean {
        rootGranted = SuShell.getAvailable(refresh = true)
        return rootGranted
    }

    /** root 探测可能耗时（授权框/超时），异步执行避免主线程 ANR */
    fun refreshRootAsync(cb: (Boolean) -> Unit) {
        Thread({ cb(refreshRoot()) }, "vf-root-check").start()
    }

    fun stats(): Map<String, Any?> = mapOf(
        "state" to state.name,
        "entries" to index.size(),
        "indexRevision" to indexRevision.get(),
        "syncing" to (syncCount.get() > 0),
        "lastScanEntries" to lastScan?.let { it.files + it.dirs },
        "lastScanMs" to lastScan?.elapsedMs,
        "lastScanAt" to lastScanAt,
        "unreadableDirs" to lastScanUnreadableDirs,
        "loadMs" to loadMs,
        "root" to rootGranted,
        "shizuku" to ShizukuShell.getAvailable(),
        "tier" to PrivShell.tier().name,
        "dbBytes" to Db.sizeBytes(appContext),
    )

    /**
     * 「这个路径为什么没被索引」：只读一次文件系统状态与内存索引，不查库、不触发同步。
     * 深度判定需要按 area 算，这里不做（[PathDiagnosis] 的 `withinDepth` 直接给 true），
     * 因此结论里 `depthKnown` 是 false——界面照实说「深度未判定」，不编。
     */
    fun diagnosePath(path: String): Map<String, Any?> {
        val policy = activeIndexConfig.scope
        val file = File(path)
        val exists = file.exists()
        val isDir = file.isDirectory
        val parent = path.substringBeforeLast('/', "/").ifEmpty { "/" }
        val inIndex = isDir && index.containsDir(path)
        val parentInIndex = index.dirId(parent) != null
        val allowed = if (isDir) policy.allowsDirectory(path) else policy.allowsFile(file.name)
        val reason = when {
            allowed -> null
            !isDir && policy.excludedExtensions.any { file.name.endsWith(".$it", ignoreCase = true) } ->
                "扩展名已在排除列表：${policy.excludedExtensions.joinToString("、")}"
            else -> "路径落在排除目录下：${policy.excludedDirectories.joinToString("、")}"
        }
        return diagnosePathCore(
            path = path,
            exists = exists,
            readable = exists && file.canRead(),
            isDir = isDir,
            inIndex = inIndex,
            parentInIndex = parentInIndex,
            allowedByScope = allowed,
            scopeReason = reason,
            withinDepth = true,
        ) + mapOf("depthKnown" to false, "depthIndexed" to (activeIndexConfig.deepData))
    }

    /** lane 的短名字，用在诊断输出里。 */
    private fun laneName(shared: Boolean, privileged: Boolean): String = when {
        shared && privileged -> "shared+privileged"
        shared -> "shared"
        privileged -> "privileged"
        else -> "-"
    }

    /**
     * 桌面端设置页要显示的「手机侧状态」：只读、便宜，随每个索引帧一起下发。
     * 深度索引 / 系统分区从最近一次扫描配置的指纹里读，紧凑数据库按索引库的页大小推，
     * 存储权限用 Environment 查询；拿不到就给 null，界面显示「未知」。
     */
    fun desktopSettings(): Map<String, Any?> {
        val config = activeIndexConfig
        val watcher = synchronized(watcherLock) { watcher }
        return desktopSettingsOf(
            deep = config.deepData,
            system = config.rootEnabled,
            pageSize = runCatching { db.rawQuery("PRAGMA page_size", null).use { c ->
                if (c.moveToFirst()) c.getLong(0) else null
            } }.getOrNull(),
            root = rootGranted,
            storage = runCatching {
                android.os.Build.VERSION.SDK_INT >= 30 &&
                    android.os.Environment.isExternalStorageManager()
            }.getOrNull(),
            watchMode = watcher?.diagnostics()?.get("mode") as? String,
            entries = index.size(),
        )
    }

    /**
     * 桌面端「重建索引」：按**当前生效的扫描配置**重扫，不需要桌面端知道那几个开关。
     * 配置从 [activeIndexConfig] 的指纹与索引库页大小推出来，scope 用库里存的那份。
     */
    /** 当前生效的扫描开关（桌面端「立即同步」要用）。 */
    val currentRootIndex: Boolean get() = activeIndexConfig.rootEnabled ?: true

    /** 当前是否开着深度索引。 */
    val currentDeepData: Boolean get() = activeIndexConfig.deepData ?: false
    /**
     * 桌面端 `SETTINGS` 用：在 [desktopSettings] 之上补三样桌面端关心的东西——
     * 当前特权层级、原生监听是否在跑、内存索引置脏多久。全部只读。
     */
    /**
     * `SETTINGS` 的应答。`relay` 是桌面端在请求里带过来的中转端口与令牌：这里先把它交给
     * [RelayShell] 缓存（应用马上就能用），再原样回显，方便桌面端确认「手机是否已采纳」。
     */
    fun desktopSettingsPayload(relay: Map<String, Any?>? = null): Map<String, Any?> {
        if (relay != null) {
            RelayShell.configure(
                (relay["port"] as? Number)?.toInt(),
                relay["token"] as? String,
            )
        }
        val watching = synchronized(watcherLock) { watcher }?.isRunning() == true
        val base = desktopSettings() + mapOf(
            "tier" to PrivShell.tier().name,
            "watching" to watching,
            "indexStaleMs" to index.staleForMs().takeIf { it > 0 },
        )
        return if (relay == null) base else base + mapOf("relay" to relay)
    }

    /**
     * 桌面端 `REBUILD`：立刻返回「有没有真的开始」。已经在扫描时返回 false，
     * 由调用方把原因告诉用户，避免排两次扫描。
     */
    fun startRebuildForDesktop(): Boolean {
        if (scanRequested) return false
        rebuildCurrentAsync { }
        return true
    }

    /** 桌面端 `SYNC`：走与「立即同步」同一条增量对账，完成时回是否成功。 */
    fun syncForDesktop(cb: (Boolean) -> Unit) {
        val config = activeIndexConfig
        syncAsync(config.rootEnabled ?: true, config.deepData ?: false) { out ->
            cb(out["ok"] == true)
        }
    }
    fun rebuildCurrentAsync(cb: (Boolean) -> Unit) {
        val config = activeIndexConfig
        val pageSize = runCatching { db.rawQuery("PRAGMA page_size", null).use { c ->
            if (c.moveToFirst()) c.getLong(0) else null
        } }.getOrNull()
        val scope = config.scope
        scanAsync(
            rootIndex = config.rootEnabled ?: true,
            systemIndex = config.systemPartitions ?: false,
            deepData = config.deepData ?: false,
            compactDb = pageSize == 8192L,
            scope = scope,
            onProgress = { _, _, _ -> },
            onDone = { result, _ -> cb(result != null) },
        )
    }
    /**
     * 诊断用只读快照：索引规模、代际、置脏年龄、上次折叠/同步、监听模式与覆盖、桌面连接。
     * 只读 volatile 字段与只读结构，不加锁阻塞、不触发重建、不改设置；`stats()` 里那次
     * su 探测（最长 5 秒）这里也不做。拿不到的字段给 null，让界面显示「未知」而不是编数字。
     */
    fun diagnostics(): Map<String, Any?> {
        val snap = index.publishedSnapshot()
        val watcher = synchronized(watcherLock) { watcher }
        val watcherInfo = watcher?.diagnostics() ?: mapOf("mode" to "none")
        return mapOf(
            "entries" to index.size(),
            "live" to snap.liveCount,
            "base" to snap.baseN,
            "tail" to snap.tailN,
            "tombstones" to index.tombstoneCount(),
            "indexRevision" to indexRevision.get(),
            "generation" to activeGeneration.get(),
            "staleMs" to index.staleForMs(),
            "lastFoldMs" to lastSyncReloadMs.takeIf { it > 0 },
            "loadMs" to loadMs,
            "syncTotal" to syncTotal.get(),
            "syncRunning" to (syncCount.get() > 0),
            "lastSyncMs" to lastSyncMs.takeIf { it > 0 },
            "lastSyncLane" to lastSyncLane.takeIf { it.isNotEmpty() },
            "lastSyncComplete" to lastSyncComplete,
            "pendingExact" to watcherSyncRouter.pendingExactCount(),
            "watcher" to watcherInfo,
            "desktop" to desktopWatching,
            "tier" to PrivShell.tier().name,
            "root" to rootGranted,
            "lastScanMs" to lastScan?.elapsedMs,
            "lastScanAt" to lastScanAt.takeIf { it > 0 },
            "lastScanEntries" to lastScan?.let { it.files + it.dirs },
        )
    }

    /**
     * 应用数据画像：按包名汇总「三类根（/data/data、Android/data、Android/obb）各占多少、
     * 子目录怎么分、最大的几个文件是哪些」。只读内存索引 + 只读 SQL：不查 su、不排同步、
     * 不改任何状态。包从索引里的目录路径认出来，所以未索引的包不会出现在列表里。
     */
    fun appDataProfilesAsync(cb: (Map<String, Any?>) -> Unit) {
        browseExec.execute {
            val payload = runCatching { buildAppDataProfiles() }.getOrElse { error ->
                Log.w("ViewFile/Apps", "app data profiles failed", error)
                mapOf(
                    "packages" to emptyList<Map<String, Any?>>(),
                    "rootAvailable" to rootGranted,
                    "error" to (error.message ?: "读取失败"),
                )
            }
            cb(payload)
        }
    }

    private fun buildAppDataProfiles(): Map<String, Any?> {
        val roots = appRootsOf(index.directoryPaths())
        if (roots.isEmpty()) {
            return mapOf("packages" to emptyList<Map<String, Any?>>(), "rootAvailable" to rootGranted)
        }
        val largest = largestAppFiles(roots)
        val packages = roots.entries.map { (pkg, kindRoots) ->
            var total: Long? = null
            val rootEntries = AppRootKind.entries.mapNotNull { kind ->
                val path = kindRoots[kind] ?: return@mapNotNull null
                val stat = index.statsFor(path)
                if (stat != null) total = (total ?: 0L) + stat.recSize
                mapOf(
                    "kind" to kind.name,
                    "label" to kind.label,
                    "path" to path,
                    "size" to stat?.recSize,
                    "count" to stat?.recCount,
                    "indexed" to (stat != null),
                )
            }
            // 子目录只在私有根下拆；没索引到就留 null，界面显示「未知」。
            val privateRoot = kindRoots[AppRootKind.PRIVATE]
            val subdirs = APP_SUBDIR_NAMES.map { name ->
                val stat = privateRoot?.let { index.statsFor(appSubdirPath(it, name)) }
                mapOf(
                    "name" to name,
                    "size" to stat?.recSize,
                    "count" to stat?.recCount,
                    "indexed" to (stat != null),
                )
            }
            Triple(pkg, total, mapOf(
                "pkg" to pkg,
                "roots" to rootEntries,
                "subdirs" to subdirs,
                "largest" to (largest[pkg] ?: emptyList<Map<String, Any?>>()),
                "totalSize" to total,
                "rootAvailable" to rootGranted,
            ))
        }.sortedWith { a, b ->
            appProfileOrder(a.first, a.second, b.first, b.second)
        }.map { it.third }
        return mapOf("packages" to packages, "rootAvailable" to rootGranted)
    }

    /**
     * 每个包最大的几个文件：只查一次「全局最大的若干行」，逐层批量补齐父行还原路径，
     * 再按包根前缀分桶。绝不按包各查一次；补链最多 12 层（超过就跳过这一行）。
     */
    private fun largestAppFiles(
        roots: Map<String, Map<AppRootKind, String>>,
        perPackage: Int = 5,
        probes: Int = 600,
    ): Map<String, List<Map<String, Any?>>> {
        val rootToPackage = HashMap<String, String>()
        for ((pkg, kindRoots) in roots) for (path in kindRoots.values) rootToPackage[path] = pkg
        data class Row(val parentId: Long, val name: String, val size: Long)
        val rows = LinkedHashMap<Long, Row>()
        val files = LinkedHashSet<Long>()
        try {
            db.rawQuery(
                "SELECT id,parent_id,name,size FROM entry WHERE type=0 AND size>0 " +
                    "ORDER BY size DESC LIMIT $probes",
                null,
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val id = cursor.getLong(0)
                    rows[id] = Row(cursor.getLong(1), cursor.getString(2), cursor.getLong(3))
                    files.add(id)
                }
            }
        } catch (t: Throwable) {
            Log.w("ViewFile/Apps", "largest files query failed", t)
            return emptyMap()
        }
        // 逐层补父行：每层把所有缺的 id 一次取回来（分块避免 SQL 变量上限）。
        repeat(12) {
            val missing = rows.values.mapTo(HashSet()) { it.parentId }
                .filterTo(HashSet()) { it > 0 && it !in rows }
            if (missing.isEmpty()) return@repeat
            for (chunk in missing.chunked(200)) {
                try {
                    db.rawQuery(
                        "SELECT id,parent_id,name,size FROM entry WHERE id IN (" +
                            chunk.joinToString(",") + ")",
                        null,
                    ).use { cursor ->
                        while (cursor.moveToNext()) {
                            val id = cursor.getLong(0)
                            rows[id] = Row(cursor.getLong(1), cursor.getString(2), cursor.getLong(3))
                        }
                    }
                } catch (t: Throwable) {
                    Log.w("ViewFile/Apps", "parent chain query failed", t)
                    return emptyMap()
                }
            }
        }
        fun pathOf(id: Long): String? {
            val parts = ArrayList<String>(12)
            var cursor = id
            var hops = 0
            while (cursor > 0 && hops < 12) {
                val row = rows[cursor] ?: return null
                parts.add(row.name)
                cursor = row.parentId
                hops++
            }
            if (cursor > 0) return null
            parts.reverse()
            return "/" + parts.joinToString("/")
        }
        val out = HashMap<String, ArrayList<Map<String, Any?>>>()
        for (id in files) {
            val row = rows[id] ?: continue
            val path = pathOf(id) ?: continue
            val owner = rootToPackage.entries
                .firstOrNull { path.startsWith("${it.key}/") }?.value ?: continue
            val bucket = out.getOrPut(owner) { ArrayList() }
            if (bucket.size >= perPackage) continue
            bucket.add(mapOf("path" to path, "size" to row.size, "name" to row.name))
        }
        return out
    }

    /** VACUUM 压缩主库（串行在 scanExec，避免与写冲突）；pageSize 用于切换页大小 */
    fun vacuumAsync(pageSize: Int?, cb: (Map<String, Any?>) -> Unit) {
        scanExec.execute {
            val hadCapture = desktopCapture != null
            if (hadCapture) closeDesktopCapture()
            val result = Db.vacuum(db, appContext, pageSize)
            if (hadCapture && desktopWatching && !ensureDesktopCapture()) {
                synchronized(sessionLock) {
                    desktopFeed?.invalidate()
                    sessionLock.notifyAll()
                }
                scheduleSyncReload()
            }
            cb(result)
        }
    }

    /** 配置指纹是否与上次扫描一致（root 开关变化时提示重扫）；排队后台执行避免与载入争抢连接 */
    fun needsRescanAsync(
        rootIndex: Boolean, systemIndex: Boolean, deepData: Boolean,
        scope: IndexScope = IndexScope.DEFAULT, cb: (Boolean) -> Unit,
    ) {
        scanExec.execute { cb(needsRescan(rootIndex, systemIndex, deepData, scope)) }
    }

    fun needsRescan(
        rootIndex: Boolean, systemIndex: Boolean, deepData: Boolean,
        scope: IndexScope = IndexScope.DEFAULT,
    ): Boolean {
        if (!activeIndexConfig.usableScope) return true
        val cur = Db.getMeta(db, "scan_cfg") ?: return true
        return cur != scanFingerprint(rootIndex, systemIndex, deepData, PrivShell.tier(), scope)
    }

    /** Privileged scanning owns these shared subtrees. */
    private fun fuseSkip(areas: List<Area>): Set<String> = areas.mapNotNullTo(HashSet()) {
        it.display.takeIf { path -> IndexScope.contains(RootScanner.FUSE_SDCARD, path) }
    }

    private fun scanFingerprint(
        rootIndex: Boolean, systemIndex: Boolean, deepData: Boolean,
        tier: PrivShell.Tier, scope: IndexScope,
    ) = "root=$rootIndex,sys=$systemIndex,deep=$deepData,tier=$tier" + scope.fingerprintSuffix()

    /**
     * 已有索引则载入内存；返回条目数，-1 = 库超内存预算已自愈重置（调用方
     * 应以精简模式重建）。每条目堆占用约 400B，按 largeMemoryClass 估算预算。
     */
    fun loadIndexAsync(cb: (Int) -> Unit) {
        scanExec.execute {
            lastScanFailureRetainedOldIndex = true
            try {
                val count = db.rawQuery("SELECT COUNT(*) FROM entry", null).use { c ->
                    if (c.moveToFirst()) c.getInt(0) else 0
                }
                val am = appContext
                    .getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager
                // SoA 实测 ~133B/条（含映射与开销）：512MB 堆可容 ~310 万条；
                // 更大规模需目录映射树解析化（backlog）或更大堆设备
                val budget = am.largeMemoryClass * 6200
                if (count > budget) {
                    Log.w("ViewFile/Scan",
                        "index $count over budget $budget (heap ${am.largeMemoryClass}MB), auto reset")
                    Db.resetForRebuild(db)
                    cb(-1)
                    return@execute
                }
                val n = if (count > 0 && index.size() == count && state == State.READY) {
                    index.size()
                } else reload("load")
                if (n > 0 && state == State.IDLE) state = State.READY
                Log.i("ViewFile/Scan", "index loaded: $n entries in ${loadMs}ms")
                cb(n)
            } catch (t: Throwable) {
                Log.e("ViewFile/Scan", "loadIndex failed (${t.javaClass.simpleName}), auto reset", t)
                Db.resetForRebuild(db)
                cb(-1)
            }
        }
    }

    /** 构建使用独立文件和线程；校验通过后在活动库写线程上切换版本。 */
    fun scanAsync(
        rootIndex: Boolean,
        systemIndex: Boolean,
        deepData: Boolean,
        compactDb: Boolean = false,
        scope: IndexScope = IndexScope.DEFAULT,
        onProgress: (files: Int, dirs: Int, current: String) -> Unit,
        onDone: (Result?, String?) -> Unit
    ) {
        if (!pendingScanRequests.compareAndSet(0, 1)) {
            onDone(null, "扫描已在进行中")
            return
        }
        cancelWatcherSettleForManualWork("scan")
        val buildHintStart = synchronized(hintLock) { hintSequence }
        buildExec.execute {
            var activated = false
            val builder = IndexBuilder(appContext, compactDb)
            try {
                check(File(RootScanner.FUSE_SDCARD).canRead()) {
                    "无法读取外部存储（缺少“所有文件访问”权限）"
                }
                val t0 = System.currentTimeMillis()
                state = State.SCANNING
                rootGranted = SuShell.getAvailable(refresh = true)
                ShizukuShell.getAvailable(refresh = true)
                builder.begin()
                var files = 0
                var dirs = 0
                var unreadable = 0
                val tier = PrivShell.tier()
                val areas = if (rootIndex) scope.restrictPrivilegedAreas(rootAreas(deepData, tier)) else emptyList()
                val fuseRoots = scope.sharedRoots.toMutableList()
                if (systemIndex) fuseRoots += listOf("/system", "/vendor", "/product", "/odm")
                val skip = fuseSkip(areas)
                for (root in fuseRoots) {
                    if (root in skip || !scope.allowsDirectory(root)) continue
                    val start = System.currentTimeMillis()
                    val count = Scanner().scanInto(builder, root, skip, scope) { f, d, path ->
                        onProgress(files + f, dirs + d, path)
                    }
                    files += count.files
                    dirs += count.dirs
                    unreadable += count.unreadable
                    logScanDone(root, count.files, count.dirs, System.currentTimeMillis() - start)
                }
                if (areas.isNotEmpty()) {
                    val nativeScanner = appContext.applicationInfo.nativeLibraryDir
                        ?.let { File(it, "libvfscan.so") }?.takeIf { it.canExecute() }?.absolutePath
                    RootScanner(nativeScanner).scanInto(builder, areas, scope) { path, f, d ->
                        onProgress(files + f, dirs + d, path)
                    }
                }
                val fingerprint = scanFingerprint(rootIndex, systemIndex, deepData, tier, scope)
                val built = builder.finish(fingerprint, scope)
                // Candidate reads are independent from active DB writers and searches.
                val fresh = Db.openDb(appContext, builder.name)
                try {
                    val start = SystemClock.elapsedRealtime()
                    val prepared = index.prepare(fresh)
                    val preparedMs = SystemClock.elapsedRealtime() - start
                    scanExec.submit {
                        Db.activate(appContext, builder.name)
                        val previous = db
                        db = fresh
                        activeIndexConfig = ActiveIndexConfig(scope, fingerprint)
                        activeGeneration.incrementAndGet()
                        activated = true
                        loadMs = preparedMs
                        reloadRequired = false
                        desktopBaselineRequested = false
                        publish(prepared, "rebuild")
                        runCatching {
                            previous.close()
                            Db.cleanObsolete(appContext, builder.name, cleanLegacy = true)
                        }.onFailure { Log.w("ViewFile/Db", "old index cleanup failed", it) }
                    }.get()
                } finally {
                    if (!activated) fresh.close()
                }

                val result = Result(built.files, built.dirs,
                    System.currentTimeMillis() - t0, areas.isNotEmpty())
                lastScan = result
                lastScanUnreadableDirs = unreadable
                if (unreadable > 0) {
                    Log.w("ViewFile/Scan", "$unreadable directories could not be listed and are missing from the index")
                }
                lastScanAt = System.currentTimeMillis()
                state = State.READY
                lastScanFailureRetainedOldIndex = false
                onDone(result, null)
            } catch (t: Throwable) {
                if (!activated) runCatching { builder.abandon() }
                    .onFailure { Log.w("ViewFile/Build", "candidate cleanup failed", it) }
                state = if (index.size() > 0) State.READY else State.IDLE
                lastScanFailureRetainedOldIndex = !activated
                Log.e("ViewFile/Scan", "scan failed", t)
                onDone(null, (t.cause ?: t).message ?: t.toString())
            } finally {
                pendingScanRequests.set(0)
                if (activated) {
                    synchronized(watcherLock) {
                        if (desktopWatching) queueWatcherEnsureLocked()
                        else watcher?.refreshRootProcess()
                    }
                    val replay = synchronized(hintLock) {
                        recentHints.filterValues { it > buildHintStart }.keys.toList()
                    }
                    synchronized(watcherLock) {
                        watcherPrivilegedRoots = if (rootIndex) {
                            scope.restrictPrivilegedAreas(rootAreas(deepData, activeIndexConfig.tier ?: PrivShell.Tier.NONE))
                                .map { it.display }
                        } else emptyList()
                        sharedDirectoryHints.retainAll { scope.relevantHint(it) }
                        rebuildReplayHints.addAll(replay.filter(scope::relevantHint))
                        while (rebuildReplayHints.size > 4096) {
                            rebuildReplayHints.remove(rebuildReplayHints.first())
                        }
                        currentWatcherConfig?.let(::replayBuildHintsLocked)
                    }
                    enqueueWatcherSync(null)
                } else {
                    scanExec.execute { if (reloadRequired) scheduleSyncReload() }
                    retryPendingWatcherSync()
                }
            }
        }
    }

    /** 同步在各阶段检查；计数避免多个排队扫描中前一个完成后错误清掉后一个请求。 */
    private val pendingScanRequests = AtomicInteger(0)
    val scanRequested: Boolean get() = pendingScanRequests.get() > 0

    fun searchAsync(query: String, limit: Int, scopes: List<String>?, cb: (List<SearchIndex.Hit>) -> Unit) {
        searchExec.execute {
            noteIndexRead()
            val t0 = System.nanoTime()
            ensureFreshForRead()
            val res = index.query(query, limit, scopes)
            val ms = (System.nanoTime() - t0) / 1_000_000.0
            val scopeText = if (scopes.isNullOrEmpty()) "ALL" else scopes.joinToString(";")
            Log.d("ViewFile/Search",
                "'$query' scopes=$scopeText -> ${res.size} hits in ${"%.2f".format(ms)}ms")
            cb(res)
        }
    }

    // ---------- 同一索引版本内的分页会话 ----------

    private val sessionLock = java.lang.Object()
    private val sessions = LinkedHashMap<Int, SearchIndex.QueryResult>(8, 0.75f, true)
    private val sessionGen = AtomicInteger(0)
    private data class ExportSession(val id: Int, val result: SearchIndex.QueryResult)
    private var exportSession: ExportSession? = null
    private var exportSessionExpiry: ScheduledFuture<*>? = null

    private fun extendExportSessionLocked(id: Int) {
        exportSessionExpiry?.cancel(false)
        exportSessionExpiry = syncReloadScheduler.schedule(
            { closeSearchExport(id) }, 60, TimeUnit.SECONDS
        )
    }

    fun closeSearchExport(id: Int) {
        val released = synchronized(sessionLock) {
            if (exportSession?.id != id) false else {
                exportSession = null
                exportSessionExpiry?.cancel(false)
                exportSessionExpiry = null
                true
            }
        }
        if (released) scanExec.execute {
            if (reloadRequired) scheduleSyncReload()
        }
    }

    private fun exportPinsOlderIndex(): Boolean = synchronized(sessionLock) {
        exportSession?.let { !index.isCurrent(it.result) } == true ||
            desktopExportRevision?.let { it != indexRevision.get() } == true
    }

    /**
     * 钉住旧快照只是「别为了省事就折叠」的理由，不该把索引拖在旧数据上：一次吃不下的增量
     * 会让索引置脏，而桌面端连着时 [desktopExportRevision] 一直钉着旧代，折叠就永远不发生了。
     * 所以脏超过 [PINNED_STALE_LIMIT_MS] 就照样折叠，代价是那一小段时间内同一堆里多一份旧 SoA。
     */
    private fun foldBlockedByPin(): Boolean =
        exportPinsOlderIndex() && index.staleForMs() < PINNED_STALE_LIMIT_MS

    fun searchStartAsync(
        query: String,
        scopes: List<String>?,
        sortKey: String,
        sortDesc: Boolean,
        category: String?,
        hideDot: Boolean,
        caseSensitive: Boolean,
        forExport: Boolean = false,
        // 自定义文件类别翻译成扩展名集合；空集合/未给表示不按扩展名过滤。
        extensions: Set<String>? = null,
        cb: (id: Int, total: Int, ms: Double) -> Unit
    ) {
        searchExec.execute {
            noteIndexRead()
            val t0 = System.nanoTime()
            ensureFreshForRead()
            if (forExport && synchronized(sessionLock) { exportSession != null }) {
                cb(-1, 0, 0.0)
                return@execute
            }
            repeat(2) {
                val r = index.queryResult(
                    query, Int.MAX_VALUE, scopes, category, hideDot, caseSensitive, extensions,
                )
                // 「相关度」是 queryResult 自己给的顺序（完全相等 > 前缀 > 子串，档内按名），
                // 不再重排；其余 key（name/size/time）一律交给 sortResult，name 升序即严格字母序。
                if (shouldSortByQueryKey(sortKey)) index.sortResult(r, sortKey, sortDesc)
                val id = synchronized(sessionLock) {
                    if (!forExport && !index.isCurrent(r)) return@synchronized null
                    val next = sessionGen.incrementAndGet()
                    if (forExport) {
                        exportSession = ExportSession(next, r)
                        extendExportSessionLocked(next)
                    } else {
                        sessions[next] = r
                        if (sessions.size > 6) sessions.remove(sessions.keys.first())
                    }
                    next
                } ?: return@repeat
                val ms = (System.nanoTime() - t0) / 1_000_000.0
                Log.i("ViewFile/Search", "session#$id '$query' hit=" + r.ids.size + " in $ms ms")
                cb(id, r.ids.size, ms)
                return@execute
            }
            cb(-1, 0, (System.nanoTime() - t0) / 1_000_000.0)
        }
    }

    fun searchPageAsync(id: Int, offset: Int, count: Int, cb: (List<SearchIndex.Hit>) -> Unit) {
        searchExec.execute {
            noteIndexRead()
            val t0 = System.nanoTime()
            val result = synchronized(sessionLock) {
                val exported = exportSession
                if (exported?.id == id) {
                    extendExportSessionLocked(id)
                    exported.result
                } else sessions[id]
            }
            val hits = result?.let { index.hitsOf(it, offset, count) }.orEmpty()
            val ms = (System.nanoTime() - t0) / 1_000_000.0
            Log.i("ViewFile/Search", "page session#$id offset=$offset n=" + hits.size + " in $ms ms")
            cb(hits)
        }
    }

    /** 全量路径（供“全选”）；失效会话返回 null。 */
    fun searchPathsAsync(id: Int, cb: (List<String>?) -> Unit) {
        searchExec.execute {
            noteIndexRead()
            val result = synchronized(sessionLock) { sessions[id] }
            cb(result?.let(index::pathsOf))
        }
    }

    fun listDirAsync(path: String, cb: (Map<String, Any?>) -> Unit) {
        // 列目录要读目录统计：算「有人在浏览」，脏了就按延迟折叠一次，别让统计长期对不上磁盘。
        noteIndexRead()
        if (index.isStale()) scheduleDeferredFold()
        browseExec.execute { cb(Fs.listDir(path)) }
    }

    /**
     * root 扫描区域。/data/data 默认只索引两层（应用目录+一级子目录）：
     * 深层是微信等应用的海量小文件（实测一台机 112 万条），全量索引
     * 内存 700MB/库 600MB+，得不偿失；浏览与按应用概览不受影响。
     */
    private fun rootAreas(deepData: Boolean, tier: PrivShell.Tier): List<Area> = when (tier) {
        PrivShell.Tier.ROOT -> listOf(
            Area("/data/media/0/Android", "/storage/emulated/0/Android"),
            Area("/data/data", "/data/data", depth = if (deepData) 0 else 2),
            Area("/data/local/tmp", "/data/local/tmp"),
        )
        // Shizuku 与 ADB 授权通道都是 shell 身份：使用共享存储视图和 tmp，不能读 /data/data。
        PrivShell.Tier.SHIZUKU -> listOf(
            Area("/storage/emulated/0/Android", "/storage/emulated/0/Android"),
            Area("/data/local/tmp", "/data/local/tmp"),
        )
        // 桌面中转与 ADB 授权通道同样是 shell 身份：共享存储视图 + tmp，读不到 /data/data。
        PrivShell.Tier.RELAY -> listOf(
            Area("/storage/emulated/0/Android", "/storage/emulated/0/Android"),
            Area("/data/local/tmp", "/data/local/tmp"),
        )
        PrivShell.Tier.ADB_SHELL -> listOf(
            Area("/storage/emulated/0/Android", "/storage/emulated/0/Android"),
            Area("/data/local/tmp", "/data/local/tmp"),
        )
        PrivShell.Tier.NONE -> emptyList()
    }

    /** 打开 app 时的增量对账：目录 mtime 比对 + root 区刷新，完成后重载内存索引 */
    fun syncAsync(rootIndex: Boolean, deepData: Boolean, cb: (Map<String, Any?>) -> Unit) {
        cancelWatcherSettleForManualWork("full-sync")
        syncAsyncInternal(rootIndex, deepData, allowDeferredContinuation = true,
            internalContinuation = false, dirtyDirectories = null) { out ->
            cb(out)
            retryPendingWatcherSync()
        }
    }

    private fun syncAsyncInternal(
        rootIndex: Boolean,
        deepData: Boolean,
        allowDeferredContinuation: Boolean,
        internalContinuation: Boolean,
        dirtyDirectories: Set<String>?,
        shared: Boolean = true,
        privileged: Boolean = true,
        cb: ((Map<String, Any?>) -> Unit)?,
    ) {
        if (scanRequested) {
            cb?.invoke(mapOf("ok" to false, "error" to "扫描请求优先"))
            return
        }
        val queuedAt = SystemClock.elapsedRealtime()
        val connection = db
        val generation = activeGeneration.get()
        val config = activeIndexConfig
        if (!config.usableScope) {
            cb?.invoke(mapOf("ok" to false, "error" to "索引范围无效，请重建索引"))
            return
        }
        val policy = config.scope
        val dirty = dirtyDirectories?.filterTo(LinkedHashSet(), policy::relevantHint)
        if (dirty?.isEmpty() == true) {
            cb?.invoke(mapOf("ok" to true, "scopeComplete" to true))
            return
        }
        val scope = planDirtyScope(dirty, if (!shared && privileged) MAX_PRIVILEGED_DIRTY_SYNC_SCOPE
            else MAX_DIRTY_SYNC_SCOPE)
        val yieldStamp = if (desktopWatching && shared && !privileged && dirtyDirectories == null) {
            synchronized(watcherLock) {
                sharedDirtyGeneration.get() to sharedWatcherRouter.hasPendingExact()
            }
        } else null
        val yielded = yieldStamp?.let { AtomicBoolean(false) }
        val yieldToSharedDirty = yieldStamp?.let { (stamp, alreadyPending) ->
            {
                val pending = desktopWatching && (alreadyPending || sharedDirtyGeneration.get() != stamp)
                if (pending) yielded?.set(true)
                pending
            }
        }
        syncCount.incrementAndGet()
        syncTotal.incrementAndGet()

        fun targetsForRoot(root: String): List<String>? {
            if (scope.full) return null
            val targets = scope.targets.filterTo(LinkedHashSet()) {
                IndexScope.contains(root, it) && policy.allowsDirectory(it)
            }
            if (IndexScope.contains(RootScanner.FUSE_SDCARD, root) &&
                dirty.orEmpty().any { IndexScope.contains(it, root) }) targets.add(root)
            return targets.toList()
        }

        fun scanner(lane: String): SyncScanner {
            Log.i("ViewFile/Sync", "probe lane=$lane wait=" +
                (SystemClock.elapsedRealtime() - queuedAt) + " ms")
            return SyncScanner(connection, index, scanExec,
                capture = { synchronized(hintLock) {
                    DirectoryProbeStamp(generation, operationSequence.get(), hintSequence)
                } },
                stillCurrent = { stamp, path ->
                    !scanRequested && db === connection && stamp.generation == activeGeneration.get() &&
                        stamp.operation == operationSequence.get() && hintIsCurrent(stamp.hint, path)
                },
                shouldStop = { scanRequested || db !== connection || activeGeneration.get() != generation },
                onChanged = { directories, needsFold ->
                    publishDesktopCommit()
                    if (needsFold) {
                        index.markStale()
                        scheduleDeferredFold()
                    }
                    if (directories) requestWatcherRefresh()
                },
                scope = policy,
                onIndexDelta = ::applyIndexDelta,
            )
        }

        val areas = lazy {
            if (config.rootEnabled ?: rootIndex) {
                policy.restrictPrivilegedAreas(rootAreas(config.deepData ?: deepData, config.tier ?: PrivShell.tier()))
            } else emptyList()
        }
        val fuse = if (shared) CompletableFuture.supplyAsync({
            val skip = fuseSkip(areas.value)
            policy.sharedRoots.mapNotNull { root ->
                if (yieldToSharedDirty?.invoke() == true) return@mapNotNull null
                if (root in skip || !policy.allowsDirectory(root)) return@mapNotNull null
                val targets = targetsForRoot(root)?.filter { path -> skip.none { IndexScope.contains(it, path) } }
                if (targets?.isEmpty() == true) return@mapNotNull null
                scanner("shared").shared(root, skip, targets, yieldToSharedDirty)
            }
        }, sharedProbeExec) else CompletableFuture.completedFuture(emptyList())

        val roots: CompletableFuture<Map<String, DirectorySyncResult>> =
            if (privileged && (config.rootEnabled ?: rootIndex)) CompletableFuture.supplyAsync({
            val results = LinkedHashMap<String, DirectorySyncResult>()
            val currentTier = PrivShell.tier()
            // Keep the active index's partition until a rebuild succeeds. ROOT can read
            // a SHIZUKU candidate's paths, while the reverse would lose private areas.
            if (currentTier != PrivShell.Tier.NONE &&
                (config.tier != PrivShell.Tier.ROOT || currentTier == PrivShell.Tier.ROOT)) {
                for (area in areas.value) {
                    if (scanRequested || db !== connection) break
                    val targets = targetsForRoot(area.display)
                    if (targets?.isEmpty() == true) continue
                    results[area.display] = scanner(area.display).privileged(area, targets)
                }
            }
            results
        }, privilegedProbeExec) else CompletableFuture.completedFuture(emptyMap())

        fuse.thenCombine(roots) { sharedResult, rootResults -> sharedResult to rootResults }
            .whenComplete { value, error ->
                syncCount.decrementAndGet()
                if (error != null) {
                    lastSyncMs = SystemClock.elapsedRealtime() - queuedAt
                    lastSyncLane = laneName(shared, privileged)
                    lastSyncComplete = false
                    Log.e("ViewFile/Sync", "sync probe failed", error)
                    cb?.invoke(mapOf("ok" to false, "error" to (error.cause?.message ?: error.toString())))
                    return@whenComplete
                }
                val (sharedResult, rootResults) = value
                val all = sharedResult + rootResults.values
                val added = all.sumOf { it.added }
                val removed = all.sumOf { it.removed }
                val updated = all.sumOf { it.updated }
                val directories = all.sumOf { it.dirs }
                val sharedYielded = yielded?.get() == true && !scanRequested && db === connection
                val complete = !sharedYielded && all.all { it.completed } && !scanRequested &&
                    db === connection && activeGeneration.get() == generation
                val elapsed = SystemClock.elapsedRealtime() - queuedAt
                val deferred = rootResults.values.sumOf { it.deferred }
                lastSyncMs = elapsed
                lastSyncLane = laneName(shared, privileged)
                lastSyncComplete = complete
                Log.i("ViewFile/Sync", "reconcile complete=$complete elapsed=$elapsed ms " +
                    "+$added -$removed ~$updated dirs=$directories deferred=$deferred sharedYielded=$sharedYielded")
                if (added + removed + updated > 0) {
                    // 增量已经把这些变化塞进内存索引；整个同步发一次出版事件给界面。
                    notifyPublished(index.size(), indexRevision.get(), "sync")
                }
                // 只有真正走完的特权区全量发现才算“刚做过”（手动同步也算）；失败的会在下一次事件到来时立刻重来。
                if (dirtyDirectories == null && privileged && complete && (config.rootEnabled ?: rootIndex)) {
                    synchronized(watcherLock) {
                        lastFullPrivilegedWalk = generation to SystemClock.elapsedRealtime()
                    }
                }
                cb?.invoke(mapOf(
                    "ok" to true, "added" to added, "removed" to removed, "updated" to updated,
                    "directoryChanged" to (directories > 0), "dirAddedRemoved" to directories,
                    "elapsedMs" to elapsed, "fuseElapsedMs" to sharedResult.sumOf { it.elapsedMs },
                    "fuseOk" to sharedResult.all { it.completed }, "rootDeferredDirs" to deferred,
                    "rootAutoContinue" to (deferred > 0 && complete),
                    "scope" to if (scope.full) "full" else "dirty",
                    "dirtyCount" to scope.requestedCount, "scopeComplete" to complete,
                    "yieldedForSharedDirty" to sharedYielded,
                    "rootAreas" to rootResults.map { (area, result) -> mapOf(
                        "area" to area, "added" to result.added, "removed" to result.removed,
                        "updated" to result.updated, "dirAddedRemoved" to result.dirs,
                        "deferredDirs" to result.deferred, "processingOk" to result.completed,
                        "elapsedMs" to result.elapsedMs,
                        "ok" to (result.completed && result.deferred == 0),
                    ) },
                    "entries" to index.size(),
                ))
                if (allowDeferredContinuation && !internalContinuation && complete && scope.full && deferred > 0) {
                    syncAsyncInternal(rootIndex, deepData, false, true, null,
                        shared = false, privileged = privileged, cb = null)
                }
            }
    }

    private fun recordHints(paths: Set<String>?) {
        if (paths.isNullOrEmpty()) return
        synchronized(hintLock) {
            val sequence = ++hintSequence
            for (path in paths) {
                recentHints.remove(path)
                recentHints[path] = sequence
            }
            val iterator = recentHints.entries.iterator()
            while (recentHints.size > 4096 && iterator.hasNext()) {
                val oldest = iterator.next()
                hintFloor = oldest.value
                iterator.remove()
            }
        }
    }

    private fun hintIsCurrent(sequence: Long, path: String): Boolean = synchronized(hintLock) {
        // Watch coverage supplies a parent for node changes. A fresh exact-directory hint
        // invalidates that listing; a change to an ancestor can also have moved this subtree.
        if (sequence < hintFloor) return@synchronized false
        var current = path
        while (current != "/") {
            if ((recentHints[current] ?: 0L) > sequence) return@synchronized false
            current = dirtyParent(current) ?: break
        }
        true
    }

    fun hintChangedDirectories(paths: Set<String>) {
        val scope = paths.asSequence().filter { it.startsWith("/") }
            .map(::normalizeIndexedDirectory).toSet()
        if (scope.isEmpty()) return
        val shared = scope.filter {
            SyncScanner.inRoot(it, RootScanner.FUSE_SDCARD) && activeIndexConfig.scope.relevantHint(it)
        }
        synchronized(watcherLock) {
            for (path in shared) {
                sharedDirectoryHints.remove(path)
                sharedDirectoryHints.add(path)
            }
            while (sharedDirectoryHints.size > 32) sharedDirectoryHints.remove(sharedDirectoryHints.first())
            if (shared.isNotEmpty()) watcher?.rememberSharedDirectories(shared.toSet())
        }
        enqueueWatcherSync(scope)
    }

    private var watcher: TreeWatcher? = null
    private val watcherLock = Any()
    private val watcherControlExec = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "vf-watch-engine").apply { isDaemon = true }
    }
    @Volatile private var watcherForegroundState = WatcherForegroundState()
    private var watcherControlRevision = 0L
    private var watcherUiConfig: WatcherSyncConfig? = null
    @Volatile private var desktopWatching = false

    private fun watcherWantedLocked(): Boolean = watcherForegroundState.desiredForeground || desktopWatching
    private data class WatcherSyncConfig(
        val rootIndex: Boolean,
        val deepData: Boolean,
        val onSynced: (Map<String, Any?>) -> Unit,
    )
    private val watcherSyncRouter = WatcherSyncConfigRouter<WatcherSyncConfig>(
        cap = MAX_PRIVILEGED_DIRTY_SYNC_SCOPE)
    private val sharedWatcherRouter = WatcherSyncConfigRouter<WatcherSyncConfig>()
    /** 最近一次特权区全量发现完成时的索引代次与时刻；换库、暂停监听后不再算数。 */
    private var lastFullPrivilegedWalk: Pair<Long, Long>? = null
    private var fullWalkRetryTask: ScheduledFuture<*>? = null
    private var watcherPrivilegedRoots: List<String>? = null
    private val sharedDirectoryHints = LinkedHashSet<String>()
    private val rebuildReplayHints = LinkedHashSet<String>()
    private var currentWatcherConfig: WatcherSyncConfig? = null

    private fun replayBuildHintsLocked(config: WatcherSyncConfig) {
        val replay = rebuildReplayHints.toList()
        rebuildReplayHints.clear()
        for (part in replay.chunked(64)) {
            syncAsyncInternal(config.rootIndex, config.deepData, false, true, part.toSet(), cb = null)
        }
    }
    private val watcherSettleExec = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "vf-watch-settle").apply { isDaemon = true }
    }
    private var watcherSettleFuture: ScheduledFuture<*>? = null
    private var watcherSettleScope: Set<String>? = null
    private var watcherSettleShared = false
    private var watcherSettlePending = false
    private var watcherSettleGeneration = 0L
    private var watcherSettleCompletedAt = 0L
    private var watcherSettleDeferredByActivity = 0
    private var watcherLastActivityAt = 0L
    private var watcherActivitySourceGeneration = 0L
    @Volatile private var watcherActiveActivitySource = Long.MIN_VALUE
    private val watcherLatestActivitySignal = AtomicReference<WatcherDirtyActivity?>(null)

    private fun cancelWatcherSettleForManualWork(reason: String) = synchronized(watcherLock) {
        cancelWatcherSettleLocked(retain = false, reason = reason)
    }

    private fun cancelWatcherSettleLocked(retain: Boolean, reason: String) {
        if (!watcherSettlePending) return
        watcherSettleFuture?.cancel(false)
        watcherSettleFuture = null
        watcherSettleGeneration++
        if (!retain) {
            watcherSettlePending = false
            watcherSettleScope = null
            watcherSettleDeferredByActivity = 0
        }
        Log.i("ViewFile/Watch", "settle cancelled reason=$reason retained=$retain")
    }

    private fun scheduleWatcherSettleLocked(scope: Set<String>, completedAt: Long, shared: Boolean): Boolean {
        if (scanRequested) return false
        watcherSettleFuture?.cancel(false)
        watcherSettleScope = scope.toSet()
        watcherSettleShared = shared
        watcherSettlePending = true
        watcherSettleCompletedAt = completedAt
        watcherSettleDeferredByActivity = 0
        val generation = ++watcherSettleGeneration
        if (!watcherWantedLocked()) {
            watcherSettleFuture = null
            Log.i("ViewFile/Watch", "settle retained while paused scope=${scope.size}")
            return false
        }
        armWatcherSettleTimerLocked(generation)
        return true
    }

    private fun armWatcherSettleTimerLocked(generation: Long) {
        val now = SystemClock.elapsedRealtime()
        val lastRelevant = maxOf(watcherLastActivityAt, watcherSettleCompletedAt)
        val delay = watcherQuietRemainingMs(lastRelevant, now)
        watcherSettleFuture = watcherSettleExec.schedule({
            val work = synchronized(watcherLock) {
                if (!watcherSettlePending || watcherSettleGeneration != generation ||
                    !watcherWantedLocked() || scanRequested
                ) return@synchronized null
                val firedAt = SystemClock.elapsedRealtime()
                val latestSignal = watcherLatestActivitySignal.get()
                if (latestSignal?.sourceId == watcherActiveActivitySource) {
                    watcherLastActivityAt = maxOf(
                        watcherLastActivityAt, latestSignal.atElapsedMs)
                }
                val relevantAt = maxOf(watcherLastActivityAt, watcherSettleCompletedAt)
                val remaining = watcherQuietRemainingMs(relevantAt, firedAt)
                if (remaining > 0L) {
                    watcherSettleFuture = null
                    armWatcherSettleTimerLocked(generation)
                    return@synchronized null
                }
                val settleScope = watcherSettleScope ?: return@synchronized null
                val deferred = watcherSettleDeferredByActivity
                val quietAge = (firedAt - relevantAt).coerceAtLeast(0L)
                watcherSettlePending = false
                watcherSettleScope = null
                watcherSettleFuture = null
                watcherSettleDeferredByActivity = 0
                val shared = watcherSettleShared
                val router = if (shared) sharedWatcherRouter else watcherSyncRouter
                router.offer(
                    settleScope,
                    cause = WatcherSyncCause.SETTLE,
                    settleDeferredByActivity = deferred,
                    quietAgeMs = quietAge,
                    quietRemainingMs = 0L,
                )?.let { it to shared }
            }
            work?.let { (launch, shared) -> launchWatcherSync(launch, shared) }
        }, delay, TimeUnit.MILLISECONDS)
        Log.i("ViewFile/Watch", "settle scheduled scope=${watcherSettleScope?.size ?: 0} " +
            "delayMs=$delay deferred=$watcherSettleDeferredByActivity")
    }

    private fun onWatcherDirtyActivity(activity: WatcherDirtyActivity) {
        watcherLatestActivitySignal.updateAndGet { previous ->
            if (activity.sourceId != watcherActiveActivitySource) previous
            else if (previous?.sourceId == activity.sourceId &&
                previous.atElapsedMs >= activity.atElapsedMs
            ) previous else activity
        }
        synchronized(watcherLock) {
            val acceptedAt = acceptWatcherActivityAt(
                watcherActiveActivitySource,
                activity.sourceId,
                watcherLastActivityAt,
                activity.atElapsedMs,
            ) ?: return@synchronized
            watcherLastActivityAt = acceptedAt
            if (watcherSettlePending && watcherSettleDeferredByActivity < Int.MAX_VALUE) {
                watcherSettleDeferredByActivity++
            }
        }
    }

    private fun resumeWatcherSettleLocked() {
        if (!watcherSettlePending || watcherSettleFuture != null || scanRequested) return
        watcherLastActivityAt = SystemClock.elapsedRealtime()
        armWatcherSettleTimerLocked(watcherSettleGeneration)
    }

    private fun refreshCurrentWatcher() = synchronized(watcherLock) {
        watcher?.refreshRootProcess()
    }

    /** 前台实时监听：变化触发增量对账，结果通过 onSynced 回调 */
    fun startWatcher(
        rootIndex: Boolean,
        deepData: Boolean,
        lifecycleIntent: Long,
        onSynced: (Map<String, Any?>) -> Unit,
    ) {
        synchronized(watcherLock) {
            val transition = applyWatcherForegroundIntent(
                watcherForegroundState, lifecycleIntent, foreground = true)
            watcherForegroundState = transition.state
            Log.i("ViewFile/Watch", "foreground start intent=$lifecycleIntent " +
                    "accepted=${transition.accepted} ensure=${transition.ensureWatcher}")
            val unhealthy = watcher?.let { !it.isRunning() || it.watchedDirCount == 0 } ?: true
            if (!transition.accepted) return
            watcherUiConfig = WatcherSyncConfig(rootIndex, deepData, onSynced)
            if (transition.ensureWatcher || unhealthy) queueWatcherEnsureLocked()
            if (desktopWatching) scanExec.execute { if (reloadRequired) scheduleSyncReload() }
        }
    }

    internal fun setDesktopCompanionActive(active: Boolean) {
        val hadWatcher = synchronized(watcherLock) {
            val running = watcher?.let { it.isRunning() && it.watchedDirCount > 0 } == true
            desktopWatching = active
            if (active) queueWatcherEnsureLocked()
            else if (!watcherWantedLocked()) stopWatcherLocked()
            running
        }
        val feed = synchronized(sessionLock) {
            desktopFeed = if (active) DesktopIndexFeed({ ++desktopClock }) else null
            sessionLock.notifyAll()
            desktopFeed
        }
        scanExec.execute {
            if (!active) {
                closeDesktopCapture()
                desktopCaptureFailed = null
                if (reloadRequired) scheduleSyncReload()
                return@execute
            }
            if (!desktopWatching) return@execute
            val capture = ensureDesktopCapture()
            if (indexRevision.get() > 0 && !reloadRequired) {
                synchronized(sessionLock) {
                    if (desktopFeed === feed) {
                        feed?.publish(desktopEpoch(), index.publishedSnapshot(), publishedScopeUsable,
                            publishedHasScanConfig, capture)
                        sessionLock.notifyAll()
                    }
                }
            }
            if (reloadRequired) scheduleSyncReload()
        }
        if (!active) return
        if (indexRevision.get() == 0L) {
            loadIndexAsync {
                refreshCurrentWatcher()
                if (desktopWatching) enqueueWatcherSync(null)
            }
        } else if (!hadWatcher) enqueueWatcherSync(null)
    }

    private fun queueWatcherEnsureLocked() {
        val controlRevision = ++watcherControlRevision
        watcherControlExec.execute { ensureWatcher(controlRevision) }
    }

    private fun ensureWatcher(controlRevision: Long) {
        synchronized(watcherLock) {
            if (controlRevision != watcherControlRevision || !watcherWantedLocked()) return
        }
        val tier = PrivShell.tier() // may probe su; never runs on the platform/main thread
        synchronized(watcherLock) {
            if (controlRevision != watcherControlRevision || !watcherWantedLocked()) return
            val active = activeIndexConfig
            val config = if (watcherForegroundState.desiredForeground) {
                checkNotNull(watcherUiConfig)
            } else WatcherSyncConfig(active.rootEnabled == true, active.deepData == true) {}
            val rootEnabled = active.rootEnabled ?: config.rootIndex
            val expectedMode = expectedWatcherMode(
                rootEnabled,
                rootTier = tier == PrivShell.Tier.ROOT,
                shizukuTier = tier == PrivShell.Tier.SHIZUKU,
            )
            currentWatcherConfig = config
            replayBuildHintsLocked(config)
            watcherPrivilegedRoots = if (rootEnabled) {
                active.scope.restrictPrivilegedAreas(rootAreas(active.deepData ?: config.deepData, active.tier ?: tier))
                    .map { it.display }
            } else emptyList()
            val pendingWork = watcherSyncRouter.updateConfig(config, desiredForeground = true)
            val pendingShared = sharedWatcherRouter.updateConfig(config, desiredForeground = true)
            watcher?.let { w ->
                if (shouldReuseWatcher(
                        w.isRunning(), w.watchedDirCount, w.mode, expectedMode)
                ) {
                    // A root-requested watcher may currently be MediaStore fallback; every
                    // new foreground intent gets one background root transition retry.
                    w.refreshRootProcess(fallbackOnly = desktopWatching)
                    resumeWatcherSettleLocked()
                    pendingWork?.let { launchWatcherSync(it, shared = false) }
                    pendingShared?.let { launchWatcherSync(it, shared = true) }
                    return
                }
                w.stop()
                watcher = null
            }
            val activitySource = ++watcherActivitySourceGeneration
            watcherActiveActivitySource = activitySource
            watcherLastActivityAt = SystemClock.elapsedRealtime()
            watcherLatestActivitySignal.set(
                WatcherDirtyActivity(activitySource, watcherLastActivityAt))
            val w = TreeWatcher(
                appContext,
                index,
                expectedMode,
                onDirty = { dirtyDirectories -> enqueueWatcherSync(dirtyDirectories) },
                activitySourceId = activitySource,
                onDirtyActivity = ::onWatcherDirtyActivity,
                eligibleDirectory = { activeIndexConfig.scope.relevantHint(it) },
                configuredSharedRoots = {
                    activeIndexConfig.scope.sharedRoots.filter { it != RootScanner.FUSE_SDCARD }
                },
                eligibleSharedProbe = { activeIndexConfig.scope.pollsShared(it) },
                lowLatency = { desktopWatching },
            )
            w.rememberSharedDirectories(sharedDirectoryHints)
            w.start()
            watcher = w
            resumeWatcherSettleLocked()
            pendingWork?.let { launchWatcherSync(it, shared = false) }
            pendingShared?.let { launchWatcherSync(it, shared = true) }
        }
    }

    private fun enqueueWatcherSync(dirtyDirectories: Set<String>?) {
        // During a candidate build preserve even hints outside the old scope for replay.
        if (scanRequested) recordHints(dirtyDirectories)
        val work = synchronized(watcherLock) {
            val relevant = dirtyDirectories?.filterTo(LinkedHashSet(), activeIndexConfig.scope::relevantHint)
            if (!scanRequested) recordHints(relevant)
            val roots = watcherPrivilegedRoots
            val shared = relevant?.filterTo(LinkedHashSet()) { path ->
                SyncScanner.inRoot(path, RootScanner.FUSE_SDCARD) &&
                    roots.orEmpty().none { SyncScanner.inRoot(path, it) }
            }
            val privileged = relevant?.filterTo(LinkedHashSet()) { path ->
                roots == null || roots.any {
                    SyncScanner.inRoot(path, it) ||
                        (IndexScope.contains(RootScanner.FUSE_SDCARD, path) && IndexScope.contains(path, it))
                }
            }
            if (desktopWatching && !shared.isNullOrEmpty()) sharedDirtyGeneration.incrementAndGet()
            fun offerLane(scope: Set<String>?, sharedLane: Boolean): RoutedWatcherSync<WatcherSyncConfig>? {
                if (scope?.isEmpty() == true || (!sharedLane && roots?.isEmpty() == true)) return null
                val router = if (sharedLane) sharedWatcherRouter else watcherSyncRouter
                if (!watcherSettlePending || watcherSettleShared != sharedLane) return router.offer(scope)
                val merged = mergeWatcherScopes(watcherSettleScope, scope,
                    cap = if (sharedLane) MAX_DIRTY_SYNC_SCOPE else MAX_PRIVILEGED_DIRTY_SYNC_SCOPE)
                val deferred = watcherSettleDeferredByActivity
                cancelWatcherSettleLocked(retain = false, reason = "new-dirty")
                return router.offer(merged, settleCoalesced = true, settleCancelled = true,
                    settleDeferredByActivity = deferred)
            }
            offerLane(shared, true) to offerLane(privileged, false)
        }
        work.first?.let { launchWatcherSync(it, shared = true) }
        work.second?.let { launchWatcherSync(it, shared = false) }
    }

    private fun launchWatcherSync(work: RoutedWatcherSync<WatcherSyncConfig>, shared: Boolean) {
        val launch = work.launch
        val config = work.config
        val lane = if (shared) "shared" else "root"
        val fullWalkWaitMs = if (!shared && launch.dirtyDirectories == null) synchronized(watcherLock) {
            fullPrivilegedWalkWaitMs(
                lastFullPrivilegedWalk?.takeIf { it.first == activeGeneration.get() }?.second,
                SystemClock.elapsedRealtime())
        } else 0L
        Log.i("ViewFile/Watch", "watcher sync launch lane=$lane scope=" +
            (launch.dirtyDirectories?.size?.toString() ?: "full") +
            " cause=" + launch.cause.name.lowercase() +
            (if (fullWalkWaitMs > 0) " fullWalkThrottled=$fullWalkWaitMs" else ""))
        val onComplete: (Map<String, Any?>) -> Unit = { out ->
            val complete = out["ok"] == true && out["scopeComplete"] == true
            val completion = synchronized(watcherLock) {
                val router = if (shared) sharedWatcherRouter else watcherSyncRouter
                val completed = router.complete(work, complete,
                    allowTrailing = watcherWantedLocked() && !scanRequested,
                    yieldedForExact = shared && out["yieldedForSharedDirty"] == true)
                if (complete && completed.trailing == null && launch.dirtyDirectories != null &&
                    launch.cause !in setOf(WatcherSyncCause.SETTLE, WatcherSyncCause.RECOVERY)) {
                    scheduleWatcherSettleLocked(launch.dirtyDirectories, SystemClock.elapsedRealtime(), shared)
                }
                completed
            }
            if (out["ok"] == true) completion.notifyConfig?.onSynced(out + mapOf(
                "lane" to lane, "cause" to launch.cause.name.lowercase()))
            Log.i("ViewFile/Watch", "watcher sync complete lane=$lane ok=$complete elapsed=" + out["elapsedMs"])
            completion.trailing?.let { launchWatcherSync(it, shared) }
        }
        fun runScope(paths: Set<String>?, cb: ((Map<String, Any?>) -> Unit)? = null) {
            syncAsyncInternal(config.rootIndex, config.deepData,
                allowDeferredContinuation = paths == null && !shared, internalContinuation = false,
                dirtyDirectories = paths, shared = shared, privileged = !shared, cb = cb)
        }
        val chunks = launch.exactBeforeFull.chunked(SyncScanner.PRIVILEGED_BATCH_SIZE)
        if (fullWalkWaitMs <= 0) {
            // The probe lane is FIFO. Exact follow-up can publish before directory discovery.
            for (chunk in chunks) runScope(chunk.toSet())
            runScope(launch.dirtyDirectories, onComplete)
            return
        }
        // 全量发现刚做过（一次要遍历所有特权目录）：这一轮只跑精确重列，全量留到限频
        // 到期再补。期间来的新提示照常合并进这份待办，不会被丢掉。
        fun deferFullWalk() {
            synchronized(watcherLock) {
                watcherSyncRouter.complete(work, successfulAndComplete = true, allowTrailing = false)
                watcherSyncRouter.offer(null, allowLaunch = false)
                if (fullWalkRetryTask?.isDone != false) {
                    fullWalkRetryTask = syncReloadScheduler.schedule(
                        { retryPendingWatcherSync() }, fullWalkWaitMs, TimeUnit.MILLISECONDS)
                }
            }
            Log.i("ViewFile/Watch", "watcher sync deferred lane=$lane " +
                "fullWalkThrottledMs=$fullWalkWaitMs exact=${launch.exactBeforeFull.size}")
        }
        if (chunks.isEmpty()) {
            deferFullWalk()
            return
        }
        val pendingChunks = AtomicInteger(chunks.size)
        val fullLaunched = AtomicBoolean(false)
        for (chunk in chunks) runScope(chunk.toSet()) { out ->
            // 全量延后了，精确重列的结果得在这里交代给界面。
            if (out["ok"] == true) {
                synchronized(watcherLock) { watcherSyncRouter.notifyConfig() }?.onSynced(
                    out + mapOf("lane" to lane, "cause" to launch.cause.name.lowercase()))
            }
            if (out["scopeComplete"] != true) {
                // 没列全（大批删除被守卫拦下，或者读不到）：全量就是确认，照旧现在就跑。
                if (fullLaunched.compareAndSet(false, true)) runScope(null, onComplete)
            } else if (pendingChunks.decrementAndGet() == 0 && !fullLaunched.get()) {
                deferFullWalk()
            }
        }
    }

    private fun retryPendingWatcherSync() {
        val work = synchronized(watcherLock) { sharedWatcherRouter.kick() to watcherSyncRouter.kick() }
        work.first?.let { launchWatcherSync(it, shared = true) }
        work.second?.let { launchWatcherSync(it, shared = false) }
    }

    fun stopWatcher(lifecycleIntent: Long) = synchronized(watcherLock) {
        val transition = applyWatcherForegroundIntent(
            watcherForegroundState, lifecycleIntent, foreground = false)
        watcherForegroundState = transition.state
        Log.i("ViewFile/Watch", "foreground stop intent=$lifecycleIntent " +
                "accepted=${transition.accepted} stop=${transition.stopWatcher}")
        if (!transition.accepted || !transition.stopWatcher) return@synchronized
        watcherUiConfig = null
        if (desktopWatching) queueWatcherEnsureLocked() else stopWatcherLocked()
    }

    private fun stopWatcherLocked() {
        watcherControlRevision++
        watcherSyncRouter.updateConfig(null, desiredForeground = false)
        sharedWatcherRouter.updateConfig(null, desiredForeground = false)
        watcherPrivilegedRoots = null
        currentWatcherConfig = null
        // 暂停期间没有监听，回来后的第一次全量发现不能被限频挡住。
        lastFullPrivilegedWalk = null
        fullWalkRetryTask?.cancel(false)
        fullWalkRetryTask = null
        cancelWatcherSettleLocked(retain = true, reason = "pause")
        watcherActiveActivitySource = Long.MIN_VALUE
        watcherLatestActivitySignal.set(null)
        watcher?.stop()
        watcher = null
    }

    fun isWatching(): Boolean = synchronized(watcherLock) { watcher?.isRunning() == true }

    /**
     * 写操作（重命名/删除）：与扫描/载入/同步/换库共用 scanExec；
     * 状态在任务真正执行时检查，避免排队期间状态变化造成竞态。
     * 成功后自动重载内存索引，把数据库的最新状态带给 UI。
     */
    /** 只读 IO（校验/文本预览）：不碰 DB 与索引，独立线程。
     *  之前走 scanExec 会被 watcher 增量同步 + SoA 重建（秒级）排队，
     *  体感“校验 20ms 却等了 5 秒”就是它。 */
    private val ioExec = Executors.newSingleThreadExecutor { r -> Thread(r, "vf-io") }

    fun ioAsync(
        cb: (Map<String, Any?>) -> Unit,
        body: () -> Map<String, Any?>
    ) {
        ioExec.execute {
            val out = try {
                body()
            } catch (t: Throwable) {
                mapOf("ok" to false, "error" to (t.message ?: t.toString()))
            }
            cb(out)
        }
    }

    // 折叠用的调度器：懒重建只在「真的有人读」时才把脏索引整份重建。
    private val syncReloadScheduler =
        Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "vf-sync-reload") }
    private var foldTask: ScheduledFuture<*>? = null
    @Volatile private var desktopBaselineRequested = false
    @Volatile private var lastSyncReloadMs = 0L
    /** 最近一次读索引的时刻（搜索/分页/浏览/桌面取帧），用来判断「现在有没有人在读」。 */
    @Volatile private var lastIndexReadAt = 0L
    private var watcherRefreshTask: ScheduledFuture<*>? = null
    private val watcherRefreshThrottle = WatcherRefreshThrottle(WATCHER_REFRESH_MIN_INTERVAL_MS)

    /** 索引是否落后于数据库；唯一权威是 [SearchIndex.stale]，这里只是沿用旧名字。 */
    private var reloadRequired: Boolean
        get() = index.isStale()
        set(value) {
            if (value) index.markStale()
        }

    private fun desktopCanDeferMobileReload(): Boolean =
        desktopWatching && !watcherForegroundState.desiredForeground && desktopCapture != null &&
            !desktopBaselineRequested && synchronized(sessionLock) {
                desktopFeed?.hasCurrentCommitBaseline() == true
            }

    private fun noteIndexRead() {
        lastIndexReadAt = SystemClock.elapsedRealtime()
    }

    private fun recentIndexRead(): Boolean =
        SystemClock.elapsedRealtime() - lastIndexReadAt < INDEX_READ_WINDOW_MS

    /** 最近这个时间窗口内有人读过索引，才值得在后台折叠。 */
    private const val INDEX_READ_WINDOW_MS = 10_000L
    /** 旧快照被钉住时，脏超过这个时间也照样折叠，见 [foldBlockedByPin]。 */
    private const val PINNED_STALE_LIMIT_MS = 60_000L

    /**
     * 只置脏，不排重建。真正重建的时机是：
     * - 搜索/桌面取帧这类「马上要读」的消费者进来时，先折叠再服务（[ensureFreshForRead]）；
     * - 有人在浏览（`Fs.listDir` 会读目录统计）时，按上一次重建耗时做一次延迟折叠；
     * - 桌面要求刷新基线（[desktopBaselineRequested]）时立刻折叠。
     * 没人读就只保留脏标记，省掉整份 SoA 重建（44 万条约 1.3 秒）。
     */
    private fun scheduleSyncReload(forceDesktopBaseline: Boolean = false) {
        index.markStale()
        if (forceDesktopBaseline) desktopBaselineRequested = true
        if (desktopBaselineRequested) {
            scheduleDeferredFold(0)
            return
        }
        if (foldBlockedByPin() || desktopCanDeferMobileReload()) return
        if (recentIndexRead()) scheduleDeferredFold()
    }

    private fun scheduleDeferredFold(delayMs: Long = syncReloadDelayMs(lastSyncReloadMs)) {
        synchronized(foldLock) {
            if (foldTask?.isDone == false) return
            foldTask = syncReloadScheduler.schedule({
                scanExec.execute {
                    if (index.isStale() && !scanRequested && !foldBlockedByPin() &&
                        !desktopCanDeferMobileReload()) {
                        runCatching { reload("lazy") }
                            .onSuccess { desktopBaselineRequested = false }
                            .onFailure { Log.w("ViewFile/Ops", "deferred index reload failed", it) }
                    }
                }
            }, delayMs.coerceAtLeast(0L), TimeUnit.MILLISECONDS)
        }
    }

    private val foldLock = Any()

    /**
     * 读之前保证索引是最新的：脏的话先在 scanExec 上折叠一次再继续（允许这次搜索多花一秒多）。
     * 调用方自己等（不占 scanExec），扫描正在进行时让位给它，避免和换库打架。
     */
    private fun ensureFreshForRead(budgetMs: Long = 5000L): Boolean {
        if (!index.isStale()) return true
        // 导出会话钉住旧快照时先不折叠：和之前一样，等它关掉再重建，避免同堆里三份 SoA。
        if (foldBlockedByPin()) return true
        val deadline = SystemClock.elapsedRealtime() + budgetMs
        while (index.isStale()) {
            val remaining = deadline - SystemClock.elapsedRealtime()
            if (remaining <= 0) return false
            val done = java.util.concurrent.CountDownLatch(1)
            scanExec.execute {
                try {
                    if (index.isStale() && !scanRequested) {
                        runCatching { reload("lazy-read") }
                            .onSuccess { desktopBaselineRequested = false }
                            .onFailure { Log.w("ViewFile/Scan", "lazy index reload failed", it) }
                    }
                } finally {
                    done.countDown()
                }
            }
            if (!done.await(remaining, TimeUnit.MILLISECONDS)) return false
            if (!index.isStale()) return true
            // 没折叠成功：多半是扫描优先，稍微等一下再试。
            Thread.sleep(50)
        }
        return true
    }

    private fun requestWatcherRefresh() = synchronized(watcherLock) {
        if (watcherRefreshTask?.isDone == false) return@synchronized
        // 重启辅助进程是一次 su，还会丢交接期间的事件：去抖之外再限频，
        // 新目录不断出现时才不会每次同步都重启一遍。
        watcherRefreshTask = syncReloadScheduler.schedule({
            watcherRefreshThrottle.refreshed(SystemClock.elapsedRealtime())
            refreshCurrentWatcher()
        }, watcherRefreshThrottle.delayMs(SystemClock.elapsedRealtime()), TimeUnit.MILLISECONDS)
    }

    fun opAsync(
        cb: (Map<String, Any?>) -> Unit,
        body: () -> Map<String, Any?>
    ) {
        scanExec.execute {
            val out = when {
                // 同步可能刚为 scanAsync 让位；若本操作排在扫描请求之前，也必须
                // 继续让位，不能在换库前插入一次 DB mutation。
                scanRequested -> mapOf("ok" to false, "error" to "扫描请求优先，请稍后再试")
                else -> try {
                    operationSequence.incrementAndGet()
                    try {
                        body()
                    } finally {
                        operationSequence.incrementAndGet()
                    }
                } catch (t: Throwable) {
                    mapOf("ok" to false, "error" to (t.message ?: t.toString()))
                }
            }
            val desktopChanges = publishDesktopCommit()
            if (desktopChanges || out["ok"] == true || (out["deleted"] as? Int ?: 0) > 0 ||
                (out["succeeded"] as? Int ?: 0) > 0) scheduleSyncReload()
            cb(out)
        }
    }
}
