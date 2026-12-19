package com.viewfile.viewfile.core

import android.database.sqlite.SQLiteDatabase
import android.util.Log
import java.util.BitSet
import java.util.concurrent.ConcurrentHashMap

/**
 * 内存索引 v5（SoA + 增量尾巴）：以“名字池 + 平行数组”取代逐条目对象模型，
 * 135 万条内存从 ~630MB 降到 ~180MB 量级。
 *
 * - namePool: 全部条目名的 UTF-8 拼接（保留原大小写），匹配用折叠字节比较
 * - tin/tout: DFS 欧拉区间——“是否在目录 X 子树下”为 O(1) 区间判断
 * - sortIdx: 按名（不分大小写）排序的密集下标排列，查询按序取前 N
 * - 路径不驻留：结果与目录映射按需沿 parent 链重建
 *
 * 增量（这一版新增）：
 * - 发布后的 base 行只读，`exportSession`/分页会话会钉住旧快照，所以增量既不改写 base，
 *   也不重排 base：新增行追加到尾部（append-only），删除按 tin 记墓碑，只有大小/时间变化
 *   的记覆盖。旧快照只看它发布时的前缀，可见性互不干扰。
 * - 查询把 base 的 sortIdx 流与尾部有序 run 用同一个折叠名比较器归并，`total` 仍是全扫计数。
 * - 目录统计与目录映射沿 parent 链就地增量维护（`dirs` 本来就是实时可变视图）。
 * - 攒到阈值（尾部/墓碑/覆盖/代数年龄）就折叠一次——折叠就是整份 `prepare()`。
 */
class SearchIndex {
    /** 命中投影：密集下标，属性经访问器读取 */
    class Hit internal constructor(val idx: Int, internal val owner: Snapshot)

    /** 目录统计：直接子项数 / 递归条数 / 递归总大小 */
    data class DirStat(val direct: Int = 0, val recCount: Int = 0, val recSize: Long = 0)

    internal class SoA(val n: Int) {
        var nameOff = IntArray(n + 1)   // 载入期原始偏移；去重后变为唯一名偏移
        var nameRef = IntArray(0)       // 去重后：条目 → 唯一名下标
        val parentId = IntArray(n)      // 密集父下标；根 = -1
        val isDir = ByteArray(n)
        val size = LongArray(n)
        val mtime = LongArray(n)
        val entryId = LongArray(n)      // 数据库 id
        val tin = IntArray(n)
        val tout = IntArray(n)
        var namePool: ByteArray = ByteArray(n * 24)  // 按需扩容
        var poolPos = 0
        var sortIdx: IntArray? = null
        // 大小写不敏感匹配用的小写名字节，按唯一名排布（foldOff 长度 = 唯一名数 + 1）。
        // 只有小写形式不能靠 ASCII 折叠得到的名字才占位，也就是带非 ASCII 字母的名字。
        var foldPool: ByteArray = ByteArray(0)
        var foldOff = IntArray(0)
    }

    internal data class Directory(val id: Long, val reconciledMtime: Long)

    /**
     * 尾部行：base 之后追加的行。数组容量可大于 [count]（追加直接写进空隙，旧快照只读前缀），
     * [tin] 就是它在尾部里的序号（先追加的祖先序号更小），所以只需要 [tout] 记区间上界。
     */
    internal class Tail(
        val count: Int,
        val entryId: LongArray,
        val parent: IntArray,
        val isDir: ByteArray,
        val size: LongArray,
        val mtime: LongArray,
        val nameOff: IntArray,
        val namePool: ByteArray,
        val foldOff: IntArray,
        val foldPool: ByteArray,
        val tout: IntArray,
        val baseAncestor: IntArray,
    )

    /** 一次增量之后的可见性：base 行按 tin 记墓碑，尾部行按尾部序号记墓碑。 */
    internal class Delta(
        val tail: Tail,
        val deadTins: BitSet,
        val deadTail: BitSet,
        /** 发布后只读：写覆盖时整份复制，旧快照仍看到它发布时的大小/时间。 */
        val overrides: Map<Int, LongArray>,
        val order: IntArray,
    )

    /** 搜索路径和目录区间随 SoA 发布，写入侧目录状态可在两次发布之间更新。 */
    internal class Snapshot(
        val soa: SoA?,
        val dirs: ConcurrentHashMap<String, Directory>,
        val dirDenseIdx: Map<String, Int>,
        val denseStats: Map<Int, DirStat>,
        val delta: Delta? = null,
        /** 名字 gram 索引（只覆盖 base 行，尾部行由查询整体当候选）；没有它时查询退回全扫。 */
        val gram: SearchGram? = null,
    ) {
        val baseN: Int get() = soa?.n ?: 0
        val tailN: Int get() = delta?.tail?.count ?: 0
        val rowCount: Int get() = baseN + tailN

        /** 活条目数：base 去掉墓碑 + 尾部去掉墓碑。 */
        val liveCount: Int
            get() {
                val d = delta ?: return baseN
                return baseN - d.deadTins.cardinality() + tailN - d.deadTail.cardinality()
            }
    }

    /** 装配用的原始行；与数据库 `entry` 一一对应，`prepare` 与测试里的全量参照共用同一条路径。 */
    internal data class BuildRow(
        val id: Long,
        val parentId: Long,
        val name: String,
        val isDir: Boolean,
        val size: Long,
        val mtime: Long,
        val listedMtime: Long? = null,
    )

    @Volatile private var snapshot = emptySnapshot()

    /**
     * 索引是否已经落后于数据库。置脏只表示「下次真正要读的时候得先折叠」，
     * 并不意味着立刻重建——同步提交本身多数能被增量吃掉，不会置脏。
     */
    @Volatile private var stale = true

    /** 置脏的时刻（单调时钟，纳秒）。不脏时清零。 */
    @Volatile private var staleSinceNanos = 0L

    /** 折叠阈值；测试里可以调小以触发折叠。 */
    @Volatile internal var deltaLimits = DeltaLimits()

    /** 当前这一代（最近一次整份重建）的开始时刻，用于代数年龄上限。 */
    private var lineageStartedAt = System.currentTimeMillis()

    /** 尾部行 id → 尾部序号；只在写线程（scanExec）里用，折叠时清空。 */
    private val tailById = HashMap<Long, Int>()

    /** 发布代次：每次整份发布或吃下一次增量都前进，UI/桌面的 revision 由它派生。 */
    @Volatile private var generation = 0L

    internal fun generation(): Long = generation

    internal fun publishedSnapshot(): Snapshot = snapshot

    /** 诊断用：当前代际里被墓碑的行数（base 区间 + 尾部）。 */
    internal fun tombstoneCount(): Int {
        val d = snapshot.delta ?: return 0
        return d.deadTins.cardinality() + d.deadTail.cardinality()
    }

    internal fun publishedRows(): SoA? = snapshot.soa

    internal fun isStale(): Boolean = stale

    /** 从置脏到现在的毫秒数；不脏时为 0。折叠被钉住的旧快照挡住时用它判「脏太久了」。 */
    internal fun staleForMs(): Long {
        val since = staleSinceNanos
        return if (!stale || since == 0L) 0L else (System.nanoTime() - since) / 1_000_000L
    }

    internal fun markStale() {
        if (!stale) staleSinceNanos = System.nanoTime()
        stale = true
    }

    fun size() = snapshot.liveCount
    fun dirId(path: String): Long? = snapshot.dirs[path]?.id
    fun dirMtime(path: String): Long? = snapshot.dirs[path]?.reconciledMtime
    fun directoryPaths(): List<String> = snapshot.dirs.keys.toList()
    internal fun directoryPathIterator(): Iterator<String> = snapshot.dirs.keys.iterator()
    fun containsDir(path: String): Boolean = snapshot.dirs.containsKey(path)

    fun statsFor(path: String): DirStat? {
        val snap = snapshot
        val idx = snap.dirDenseIdx[path] ?: return null
        return snap.denseStats[idx]
    }

    fun pruneDirMaps(prefix: String) {
        val snap = snapshot
        val descendants = if (prefix.endsWith("/")) prefix else "$prefix/"
        snap.dirs.keys.removeIf { it == prefix || it.startsWith(descendants) }
        val index = snap.dirDenseIdx as? MutableMap<String, Int>
        index?.keys?.removeIf { it == prefix || it.startsWith(descendants) }
    }

    fun pruneDirMapsAll(prefixes: List<String>) {
        if (prefixes.isEmpty()) return
        if (prefixes.size == 1) {
            pruneDirMaps(prefixes.single())
            return
        }
        val snap = snapshot
        val removed = prefixes.toHashSet()
        snap.dirs.keys.removeIf { path -> underAny(path, removed) }
        val index = snap.dirDenseIdx as? MutableMap<String, Int>
        index?.keys?.removeIf { path -> underAny(path, removed) }
    }

    private fun underAny(path: String, removed: Set<String>): Boolean {
        var ancestor = path
        while (ancestor !in removed && ancestor != "/") {
            ancestor = ancestor.substringBeforeLast('/').ifEmpty { "/" }
        }
        return ancestor in removed
    }

    fun markDir(path: String, id: Long, mtime: Long) {
        snapshot.dirs[path] = Directory(id, mtime)
    }

    // ---------- 结果访问器 ----------

    fun nameOf(h: Hit): String = IndexRows.name(h.owner, h.idx)

    fun isDirOf(h: Hit): Boolean = IndexRows.isDir(h.owner, h.idx)

    fun sizeOf(h: Hit): Long = IndexRows.size(h.owner, h.idx)

    fun mtimeOf(h: Hit): Long = IndexRows.mtime(h.owner, h.idx)

    fun idOf(h: Hit): Long = IndexRows.entryId(h.owner, h.idx)

    /** 沿 parent 链重建完整显示路径 */
    fun pathOf(h: Hit): String = IndexRows.path(h.owner, h.idx)

    // 虚拟下标读写穿透（base 行在 [0, baseN)，尾部行在 [baseN, baseN + tailN)）全部在
    // [IndexRows] 里：桌面 wire、测试与索引内部共用同一份，避免两套读法漂移。

    // ---------- 载入 ----------

    internal fun publish(prepared: Snapshot): Int {
        snapshot = prepared
        stale = false
        staleSinceNanos = 0L
        lineageStartedAt = System.currentTimeMillis()
        generation++
        tailById.clear()
        return prepared.liveCount
    }

    internal fun isCurrent(result: QueryResult): Boolean = result.snap === snapshot

    /** 调用方串行化写入，让构建期间的各段读取看到同一个数据库状态。 */
    internal fun prepare(db: SQLiteDatabase): Snapshot {
        val t0 = System.currentTimeMillis()
        val total = db.rawQuery("SELECT COUNT(*) FROM entry", null).use { c ->
            if (c.moveToFirst()) c.getInt(0) else 0
        }
        if (total == 0) {
            val built = finishBuild(SoA(0), 0, emptyMap())
            Log.i("ViewFile/Scan", "SoA built: 0 entries")
            return built
        }

        val s = SoA(total)
        val laterParents = HashMap<Int, Long>()
        val reconciled = HashMap<Int, Long>()

        var dense = 0
        var lastId = 0L
        while (true) {
            var got = 0
            db.rawQuery(
                "SELECT e.id,e.parent_id,e.name,e.type,e.size,e.mtime,d.listed_mtime " +
                        "FROM entry e LEFT JOIN dir_sync d ON d.id=e.id " +
                        "WHERE e.id>? ORDER BY e.id LIMIT 16000",
                arrayOf(lastId.toString())
            ).use { c ->
                while (c.moveToNext()) {
                    lastId = c.getLong(0)
                    val name = c.getString(2)
                    val need = name.toByteArray(Charsets.UTF_8)
                    if (s.poolPos + need.size > s.namePool.size) {
                        val grown = ByteArray(maxOf(s.poolPos + need.size, s.namePool.size * 3 / 2))
                        System.arraycopy(s.namePool, 0, grown, 0, s.poolPos)
                        s.namePool = grown
                    }
                    System.arraycopy(need, 0, s.namePool, s.poolPos, need.size)
                    s.nameOff[dense] = s.poolPos
                    s.poolPos += need.size
                    val parent = c.getLong(1)
                    s.parentId[dense] = when {
                        parent == 0L -> -1
                        parent < lastId -> findDenseEntry(s.entryId, dense, parent).also {
                            check(it >= 0) { "Index entry has no parent $parent" }
                        }
                        else -> {
                            laterParents[dense] = parent
                            -1
                        }
                    }
                    s.isDir[dense] = if (c.getInt(3) == 1) 1 else 0
                    s.size[dense] = c.getLong(4)
                    s.mtime[dense] = c.getLong(5)
                    s.entryId[dense] = lastId
                    if (!c.isNull(6)) reconciled[dense] = c.getLong(6)
                    dense++
                    got++
                }
            }
            if (got == 0) break
        }
        s.nameOff[dense] = s.poolPos
        for ((entry, parent) in laterParents) {
            s.parentId[entry] = findDenseEntry(s.entryId, dense, parent)
            check(s.parentId[entry] >= 0) { "Index entry has no parent $parent" }
        }
        val built = finishBuild(s, dense, reconciled)
        Log.i("ViewFile/Scan",
            "SoA built: $dense entries, ${s.nameOff.size - 1} uniq names, " +
                    "pool ${(s.namePool.size shr 10)}KB, ${System.currentTimeMillis() - t0}ms")
        return built
    }

    /**
     * 按与 `prepare` 完全相同的流程装配快照，只是行来自内存而不是数据库。
     * 测试里用它生成「同内容全量重建」的参照，保证比较的是同一条流水线。
     * [gram] 为 false 时不建 gram 索引——参照物要能走「全扫」那条路，才能和加速路径比对。
     */
    internal fun buildFromRows(rows: List<BuildRow>, gram: Boolean = true): Snapshot {
        val s = SoA(rows.size)
        val denseOf = HashMap<Long, Int>(maxOf(16, rows.size * 2))
        val total = rows.sumOf { it.name.toByteArray(Charsets.UTF_8).size }
        s.namePool = ByteArray(maxOf(total, 16))
        var pos = 0
        for ((i, row) in rows.withIndex()) {
            val bytes = row.name.toByteArray(Charsets.UTF_8)
            System.arraycopy(bytes, 0, s.namePool, pos, bytes.size)
            s.nameOff[i] = pos
            pos += bytes.size
            s.isDir[i] = if (row.isDir) 1 else 0
            s.size[i] = if (row.isDir) 0 else row.size
            s.mtime[i] = row.mtime
            s.entryId[i] = row.id
            denseOf[row.id] = i
        }
        s.nameOff[rows.size] = pos
        s.poolPos = pos
        for ((i, row) in rows.withIndex()) {
            s.parentId[i] = if (row.parentId == 0L) -1 else (denseOf[row.parentId] ?: -1)
        }
        val reconciled = HashMap<Int, Long>()
        for ((i, row) in rows.withIndex()) {
            row.listedMtime?.let { reconciled[i] = it }
        }
        return finishBuild(s, rows.size, reconciled, gram)
    }

    /**
     * 载入后半段：欧拉区间 → 排序 → 名字池去重 → 目录映射/统计 → gram 索引。
     * 与数据库无关，所以全量参照与增量测试都能走这里。
     */
    private fun finishBuild(
        s: SoA,
        dense: Int,
        reconciled: Map<Int, Long>,
        withGram: Boolean = true,
    ): Snapshot {
        assignDirectoryIntervals(s.parentId, s.tin, s.tout)
        // 排序 + 池去重必须先于目录映射：pathOfIdx 依赖去重后的 nameRef/nameOff
        // （曾因顺序颠倒，目录映射读到 IntArray(0) 的 nameRef → length=0; index=0）
        // 免装箱 IntArray 三路快排（按名、折叠大小写）；装箱排序在 5M 时瞬时 +80MB
        val order = IntArray(dense) { it }
        poolSort(s, order, 0, dense - 1)

        // 名字池去重：排序后同名相邻 → 唯一名池 + 引用数组（cache/.log 等重复名占大头）
        val uniq = ByteArray(s.poolPos)
        val uniqOff = IntArray(dense + 1)
        val nameRef = IntArray(dense)
        var uc = 0
        var upos = 0
        var i0 = 0
        while (i0 < dense) {
            val head = order[i0]
            val a = s.nameOff[head]
            val b = s.nameOff[head + 1]
            System.arraycopy(s.namePool, a, uniq, upos, b - a)
            uniqOff[uc] = upos
            upos += b - a
            var j = i0
            while (j < dense && cmpNameExact(s, order[j], head)) {
                nameRef[order[j]] = uc
                j++
            }
            uc++
            i0 = j
        }
        uniqOff[uc] = upos
        s.namePool = uniq.copyOf(upos)
        s.nameOff = uniqOff.copyOf(uc + 1)
        s.nameRef = nameRef
        s.sortIdx = order
        buildFoldPool(s)

        // 目录映射 + 统计全部构建在局部变量中，完成前不触碰当前服务代际。
        val directories = ConcurrentHashMap<String, Directory>(maxOf(16, dense / 4))
        val dirIndex = ConcurrentHashMap<String, Int>(maxOf(16, dense / 4))
        for (i in 0 until dense) {
            if (s.isDir[i].toInt() != 1) continue
            val path = IndexRows.pathOfNative(s, null, i)
            directories[path] = Directory(s.entryId[i], reconciled[i] ?: s.mtime[i])
            dirIndex[path] = i
        }
        val aggregate = aggregateDirectoryStats(s.parentId, s.isDir, s.size, s.tin)
        val stats = ConcurrentHashMap<Int, DirStat>(maxOf(16, aggregate.size))
        for ((idx, st) in aggregate) {
            stats[idx] = DirStat(st.direct, st.recursiveCount, st.recursiveSize)
        }
        val gram = if (withGram && dense > 0) buildGram(s, dense, order) else null
        return Snapshot(s, directories, dirIndex, stats, gram = gram)
    }

    /**
     * 建 gram 索引：按 sortIdx 走一遍，同名的行只折一次名字，再整组交给 [SearchGram.addRows]。
     * 折叠规则与查询路径一致（`foldPool` 有就用它，否则按 ASCII 折叠原名字节），
     * 否则候选集合就不是命中的超集了。
     */
    private fun buildGram(s: SoA, dense: Int, order: IntArray): SearchGram {
        val gram = SearchGram(dense)
        var rows = IntArray(64)
        var buffer = ByteArray(256)
        var i = 0
        while (i < dense) {
            val ref = s.nameRef[order[i]]
            var j = i + 1
            while (j < dense && s.nameRef[order[j]] == ref) j++
            val count = j - i
            if (rows.size < count) rows = IntArray(count)
            for (k in 0 until count) rows[k] = order[i + k]

            var foldedSize = 0
            if (s.foldOff.isNotEmpty() && s.foldOff[ref + 1] > s.foldOff[ref]) {
                foldedSize = s.foldOff[ref + 1] - s.foldOff[ref]
                if (buffer.size < foldedSize) buffer = ByteArray(foldedSize)
                System.arraycopy(s.foldPool, s.foldOff[ref], buffer, 0, foldedSize)
            } else {
                val from = s.nameOff[ref]
                val to = s.nameOff[ref + 1]
                foldedSize = to - from
                if (buffer.size < foldedSize) buffer = ByteArray(foldedSize)
                for (k in 0 until foldedSize) {
                    val c = s.namePool[from + k].toInt() and 0xFF
                    buffer[k] = if (c in 0x41..0x5A) (c + 32).toByte() else s.namePool[from + k]
                }
            }
            gram.addRows(rows, count, buffer, foldedSize)
            i = j
        }
        return gram
    }

    // ---------- 查询 ----------

    /** 查询会话：索引代 + 命中的密集下标（按需物化成 Hit，避免一次性构造大列表） */
    class QueryResult internal constructor(
        internal val snap: Snapshot,
        internal val ids: IntArray,
        internal val totalBeforeLimit: Int
    )

    /** 物化一段命中（懒加载分页用） */
    fun hitsOf(r: QueryResult, offset: Int, count: Int): List<Hit> {
        if (offset < 0 || offset >= r.ids.size || count <= 0) return emptyList()
        val end = minOf(offset + count, r.ids.size)
        val out = ArrayList<Hit>(end - offset)
        for (i in offset until end) out.add(Hit(r.ids[i], r.snap))
        return out
    }

    /** 会话内全量路径（轻量：只传字符串，供“全选”等操作） */
    fun pathsOf(r: QueryResult): List<String> {
        if (r.snap.soa == null) return emptyList()
        val out = ArrayList<String>(r.ids.size)
        for (i in r.ids) out.add(IndexRows.path(r.snap, i))
        return out
    }

    /** 会话排序：name=按折叠名重排（查询结果默认是相关度序，显式按名字排序时才动）；size/time=并行数组比较排序 */
    fun sortResult(r: QueryResult, key: String, desc: Boolean) {
        if (r.snap.soa == null) return
        when (key) {
            "name" -> {
                val s = r.snap.soa!!
                val tail = r.snap.delta?.tail
                val boxed = r.ids.toTypedArray()
                boxed.sortWith { x, y -> cmpFolded(s, tail, x, y) }
                for (i in boxed.indices) r.ids[i] = boxed[i]
                if (desc) r.ids.reverse()
            }
            "size" -> {
                val boxed = r.ids.toTypedArray()
                boxed.sortWith { x, y -> IndexRows.size(r.snap, x).compareTo(IndexRows.size(r.snap, y)) }
                for (i in boxed.indices) r.ids[i] = boxed[i]
                if (desc) r.ids.reverse()
            }
            "time" -> {
                val boxed = r.ids.toTypedArray()
                boxed.sortWith { x, y -> IndexRows.mtime(r.snap, x).compareTo(IndexRows.mtime(r.snap, y)) }
                for (i in boxed.indices) r.ids[i] = boxed[i]
                if (desc) r.ids.reverse()
            }
        }
    }

    /** 分类缓存（按快照代计算一次）：0 其他 1 图 2 视 3 音 4 文档 5 APK 6 压缩 */
    @Volatile private var catGen: Snapshot? = null
    @Volatile private var catArr: ByteArray? = null
    @Volatile private var catBaseSoa: SoA? = null
    @Volatile private var catBaseArr: ByteArray? = null

    private fun categoryArray(snap: Snapshot): ByteArray? {
        val s = snap.soa ?: return null
        if (catGen === snap && catArr != null) return catArr
        // base 部分按 SoA 缓存：同一个 base 在多次增量之间不变，不必每次全新字符串一遍。
        val base = if (catBaseSoa === s && catBaseArr != null) catBaseArr!! else {
            val arr = ByteArray(s.n)
            for (i in 0 until s.n) {
                val ref = s.nameRef[i]
                val a = s.nameOff[ref]
                arr[i] = FileCategories.ofName(
                    String(s.namePool, a, s.nameOff[ref + 1] - a, Charsets.UTF_8))
            }
            catBaseSoa = s
            catBaseArr = arr
            arr
        }
        val tailN = snap.tailN
        val arr = if (tailN == 0) base else {
            val tail = snap.delta!!.tail
            val grown = base.copyOf(s.n + tailN)
            for (t in 0 until tailN) {
                val a = tail.nameOff[t]
                grown[s.n + t] = FileCategories.ofName(
                    String(tail.namePool, a, tail.nameOff[t + 1] - a, Charsets.UTF_8))
            }
            grown
        }
        catGen = snap
        catArr = arr
        return arr
    }

    /**
     * 多关键词 AND 折叠子串匹配；scopes 非空时用欧拉区间 O(1) 过滤。
     * 支持 >10mb / 1mb..50mb / >2024-01-01 / today 等语法 token 与 category 类型过滤。
     * 空关键词 + scopes = 列出范围内条目；按 sortIdx 序（尾部行按名字归并进去）。
     */
    fun query(raw: String, limit: Int, scopes: List<String>? = null): List<Hit> {
        val r = queryResult(raw, limit, scopes, null)
        return hitsOf(r, 0, Int.MAX_VALUE)
    }

    fun queryResult(
        raw: String,
        limit: Int,
        scopes: List<String>? = null,
        category: String? = null,
        hideDot: Boolean = false,
        caseSensitive: Boolean = false,
        extensions: Set<String>? = null
    ): QueryResult {
        val snap = snapshot
        val s = snap.soa ?: return QueryResult(snap, IntArray(0), 0)
        val baseN = s.n
        val delta = snap.delta
        val tail = delta?.tail
        val tailN = tail?.count ?: 0
        val rows = baseN + tailN
        if (rows == 0) return QueryResult(snap, IntArray(0), 0)

        // 范围：base 行用欧拉区间；尾部行要么落在尾部本地区间，要么上溯到最近的 base 祖先。
        val normalizedScopes = scopes?.filter { it.startsWith('/') }?.map(::normalizeIndexedDirectory)
        val requestedScopes = normalizedScopes?.takeUnless { "/" in it }
        val baseRanges = ArrayList<IntArray>(4)
        val tailRanges = ArrayList<IntArray>(4)
        if (requestedScopes != null) {
            for (path in requestedScopes) {
                val idx = snap.dirDenseIdx[path] ?: continue
                when {
                    idx < 0 -> continue
                    idx < baseN -> baseRanges.add(intArrayOf(s.tin[idx], s.tout[idx]))
                    tail != null && idx < baseN + tailN ->
                        tailRanges.add(intArrayOf(idx - baseN, tail.tout[idx - baseN]))
                }
            }
            if (baseRanges.isEmpty() && tailRanges.isEmpty()) return QueryResult(snap, IntArray(0), 0)
        }
        val hasScope = requestedScopes != null

        val f = SearchQueryParser.parse(raw)
        // 大小写敏感时保留原始大小写（折叠在比较期做，不在分词期破坏）
        val q = if (caseSensitive) f.text.trim() else f.text.trim().lowercase()
        val tokens = q.split(' ', '\t').filter { it.isNotEmpty() }
            .map { it.toByteArray(Charsets.UTF_8) }
        val wantCat = FileCategories.idOf(category)
        val cats = if (wantCat != 0.toByte()) categoryArray(snap) else null
        // 自定义文件类别：界面把「名称 + 扩展名集合」翻译成这个参数，与 category 可叠加（取交集）。
        // 空集合表示不过滤（用户把某个类别清空了就当没选），扩展名一律按小写比较。
        val extFilter = extensions?.mapNotNull { e ->
            e.trim().removePrefix(".").lowercase().takeIf { it.isNotEmpty() }
        }?.toSet()?.takeIf { it.isNotEmpty() }
        val overrides = delta?.overrides?.takeIf { it.isNotEmpty() }
        var ids = IntArray(64)
        var hits = 0
        var total = 0

        fun nameContains(i: Int, tok: ByteArray): Boolean {
            if (i < baseN) {
                val r = s.nameRef[i]
                val useFold = !caseSensitive && s.foldOff.isNotEmpty() && s.foldOff[r + 1] > s.foldOff[r]
                // 有 Unicode 小写形式的名字直接和已经转成小写的查询词比字节。
                val pool = if (useFold) s.foldPool else s.namePool
                val a = if (useFold) s.foldOff[r] else s.nameOff[r]
                val b = if (useFold) s.foldOff[r + 1] else s.nameOff[r + 1]
                return bytesContain(pool, a, b, tok, fold = !caseSensitive && !useFold)
            }
            val t = i - baseN
            val at = tail!!
            val useFold = !caseSensitive && at.foldOff[t + 1] > at.foldOff[t]
            val pool = if (useFold) at.foldPool else at.namePool
            val a = if (useFold) at.foldOff[t] else at.nameOff[t]
            val b = if (useFold) at.foldOff[t + 1] else at.nameOff[t + 1]
            return bytesContain(pool, a, b, tok, fold = !caseSensitive && !useFold)
        }

        fun inScope(i: Int): Boolean {
            if (!hasScope) return true
            if (i < baseN) {
                val t = s.tin[i]
                for (r in baseRanges) if (t >= r[0] && t < r[1]) return true
                return false
            }
            val t = i - baseN
            for (r in tailRanges) if (t >= r[0] && t < r[1]) return true
            val ancestor = tail!!.baseAncestor[t]
            if (ancestor < 0) return false
            val at = s.tin[ancestor]
            for (r in baseRanges) if (at >= r[0] && at < r[1]) return true
            return false
        }

        fun isDotName(i: Int): Boolean {
            val pool = IndexRows.namePool(snap, i)
            return IndexRows.nameStart(snap, i) < IndexRows.nameEnd(snap, i) &&
                pool[IndexRows.nameStart(snap, i)] == '.'.code.toByte()
        }

        /** 名字的后缀（不含点），小写；没有后缀时返回空串。 */
        fun extensionOf(i: Int): String {
            val pool = IndexRows.namePool(snap, i)
            val start = IndexRows.nameStart(snap, i)
            val end = IndexRows.nameEnd(snap, i)
            var dot = end - 1
            while (dot >= start) {
                if (pool[dot] == '.'.code.toByte()) {
                    return if (dot == end - 1) ""
                    else String(pool, dot + 1, end - dot - 1, Charsets.UTF_8).lowercase()
                }
                dot--
            }
            return ""
        }

        fun sizeOfRow(i: Int): Long {
            if (overrides != null) overrides[i]?.let { return it[0] }
            return if (i < baseN) s.size[i] else tail!!.size[i - baseN]
        }

        fun mtimeOfRow(i: Int): Long {
            if (overrides != null) overrides[i]?.let { return it[1] }
            return if (i < baseN) s.mtime[i] else tail!!.mtime[i - baseN]
        }

        fun matches(i: Int): Boolean {
            if (!IndexRows.isAlive(snap, i)) return false
            if (hasScope && !inScope(i)) return false
            if (hideDot && isDotName(i)) return false
            for (tok in tokens) {
                if (!nameContains(i, tok)) return false
            }
            if (f.sizeMin != null && sizeOfRow(i) < f.sizeMin!!) return false
            if (f.sizeMax != null && sizeOfRow(i) > f.sizeMax!!) return false
            if (f.timeMin != null && mtimeOfRow(i) < f.timeMin!!) return false
            if (f.timeMax != null && mtimeOfRow(i) >= f.timeMax!!) return false
            if (cats != null && cats[i] != wantCat) return false
            if (extFilter != null && extensionOf(i) !in extFilter) return false
            return true
        }

        if (q.isEmpty() && !hasScope && !f.hasRange && cats == null && extFilter == null) {
            return QueryResult(snap, IntArray(0), 0)
        }

        // gram 候选：只覆盖 base 行；尾部行整体当候选（尾部最多占 1/8 行，省一次重建 gram）。
        // null = 这条路加速不了（没有 gram、空查询、含通配元字符），退回全扫；空集合 = 肯定无命中。
        val candidates: BitSet? = if (tokens.isEmpty()) null else
            snap.gram?.plan(tokens)?.also { bits -> if (tailN > 0) bits.set(baseN, baseN + tailN) }

        // 命中排序：完全相等 > 前缀命中 > 其他子串命中；同一档内保持原来的折叠名序。
        // 两边的折叠名都按 [SearchGramText] 折过，所以大小写敏感查询的排序也是大小写无关的。
        val exactTarget = if (tokens.isEmpty()) null else SearchGramText.foldText(q)
        val prefixTarget = tokens.firstOrNull()?.let { SearchGramText.foldToken(it) }
        val rankBuckets = if (tokens.isNotEmpty() && limit > 0) {
            arrayOf(HitBucket(limit), HitBucket(limit), HitBucket(limit))
        } else null
        val ranked = rankBuckets != null

        fun rankOf(i: Int): Int {
            if (exactTarget != null &&
                matchesFoldedName(s, tail, baseN, i, exactTarget, prefixOnly = false)
            ) {
                return 0
            }
            if (prefixTarget != null &&
                matchesFoldedName(s, tail, baseN, i, prefixTarget, prefixOnly = true)
            ) {
                return 1
            }
            return 2
        }

        val baseOrder = s.sortIdx
        val seq: IntIterator = if (tailN > 0 && baseOrder != null) {
            // base 的 sortIdx 流与尾部有序 run 归并；两侧都按折叠名有序。
            val at = tail!!
            val tailOrder = delta!!.order
            object : IntIterator() {
                var b = 0
                var t = 0
                override fun hasNext() = b < baseN || t < tailOrder.size
                override fun nextInt(): Int {
                    if (b >= baseN) return tailOrder[t++]
                    if (t >= tailOrder.size) return baseOrder[b++]
                    val bx = baseOrder[b]
                    val tx = tailOrder[t]
                    return if (cmpFolded(s, at, bx, tx) <= 0) {
                        b++
                        bx
                    } else {
                        t++
                        tx
                    }
                }
            }
        } else {
            // 没有 sortIdx 的快照（手工构造的）不按名字排序，base 之后接上尾部即可。
            val total = baseN + tailN
            object : IntIterator() {
                var p = 0
                override fun hasNext() = p < total
                override fun nextInt() = if (baseOrder != null) baseOrder[p++] else p - 1
            }
        }
        while (seq.hasNext()) {
            val i = seq.nextInt()
            // 候选过滤放在最前面：绝大多数行在这里就被排除了，省掉后面每个 token 的字节比较。
            if (candidates != null && !candidates.get(i)) continue
            if (!matches(i)) continue
            total++
            if (rankBuckets != null) {
                rankBuckets[rankOf(i)].add(i)
            } else if (hits < limit) {
                if (hits == ids.size) ids = ids.copyOf(ids.size * 2)
                ids[hits++] = i
            }
        }
        val buckets = if (ranked) rankBuckets!! else return QueryResult(snap, ids.copyOf(hits), total)
        val wanted = minOf(limit, buckets.sumOf { it.size })
        val out = IntArray(wanted)
        var p = 0
        for (bucket in buckets) {
            val take = minOf(bucket.size, wanted - p)
            if (take > 0) System.arraycopy(bucket.array, 0, out, p, take)
            p += take
            if (p >= wanted) break
        }
        return QueryResult(snap, out, total)
    }

    /**
     * 折叠名与目标字节的比较：[prefixOnly] 为 false 时要求整体相等，为 true 时要求以它开头。
     * 与 [bytesContain] 用同一套池与折叠规则（有 `foldPool` 用它，否则比较时折 ASCII 大写），
     * 所以排序档位的判定和命中判定是同一种语义。
     */
    private fun matchesFoldedName(
        s: SoA,
        tail: Tail?,
        baseN: Int,
        index: Int,
        target: ByteArray,
        prefixOnly: Boolean,
    ): Boolean {
        val pool: ByteArray
        var a: Int
        var b: Int
        var fold: Boolean
        if (index < baseN) {
            val ref = s.nameRef[index]
            if (s.foldOff.isNotEmpty() && s.foldOff[ref + 1] > s.foldOff[ref]) {
                pool = s.foldPool; a = s.foldOff[ref]; b = s.foldOff[ref + 1]; fold = false
            } else {
                pool = s.namePool; a = s.nameOff[ref]; b = s.nameOff[ref + 1]; fold = true
            }
        } else {
            val t = index - baseN
            val at = tail ?: return false
            if (at.foldOff[t + 1] > at.foldOff[t]) {
                pool = at.foldPool; a = at.foldOff[t]; b = at.foldOff[t + 1]; fold = false
            } else {
                pool = at.namePool; a = at.nameOff[t]; b = at.nameOff[t + 1]; fold = true
            }
        }
        val length = b - a
        if (prefixOnly) {
            if (target.size > length) return false
        } else if (target.size != length) {
            return false
        }
        for (k in target.indices) {
            var c = pool[a + k].toInt() and 0xFF
            if (fold && c in 0x41..0x5A) c += 32
            if (c != (target[k].toInt() and 0xFF)) return false
        }
        return true
    }

    /** 排序分档用的定长桶：按名字序追加，超过 [cap] 之后丢弃（同档内先到的一定是更靠前的名字）。 */
    private class HitBucket(private val cap: Int) {
        var array = IntArray(minOf(cap, 64))
            private set
        var size = 0
            private set

        fun add(value: Int) {
            if (size >= cap) return
            if (size == array.size) array = array.copyOf(minOf(cap, array.size * 2))
            array[size++] = value
        }
    }

    // ---------- 增量 ----------

    /**
     * 把一次同步提交的增量塞进当前快照。返回 true 表示索引已经与数据库一致；
     * false 表示这次变化表达不了（或已经置脏），调用方不要当它是同步的。
     *
     * 只在写线程（scanExec）调用：它会就地追加尾部数组、改目录映射与统计。
     * 尾部数组只写旧快照 count 之后的空间，旧快照读不到；墓碑与覆盖都换新实例，
     * 所以已发布快照的可见性不受影响。
     */
    internal fun applyDelta(changes: IndexDelta): Boolean {
        if (stale) return false
        val snap = snapshot
        val s = snap.soa ?: return false
        if (changes.isEmpty()) return true
        val prev = snap.delta
        val baseN = s.n
        val prevTailN = prev?.tail?.count ?: 0
        val tail = prev?.tail
        val rows = baseN + prevTailN

        // 阈值：先判断，任何一项超了就交给折叠（此时还没有改动任何结构）。
        if (prevTailN + changes.added.size > tailLimit(rows)) return false
        var incomingDeaths = changes.removed.size
        val subtreeRows = IntArray(changes.removedSubtrees.size) { i ->
            val idx = resolveLive(snap, changes.removedSubtrees[i])
            val covered = when {
                idx < 0 -> 0
                idx < baseN -> s.tout[idx] - s.tin[idx]
                tail != null && idx < baseN + prevTailN ->
                    tail.tout[idx - baseN] - (idx - baseN)
                else -> 0
            }
            incomingDeaths += covered
            idx
        }
        val deadNow = (prev?.deadTins?.cardinality() ?: 0) + (prev?.deadTail?.cardinality() ?: 0)
        if (deadNow + incomingDeaths > tombstoneLimit(rows)) return false
        val overrideCount = (prev?.overrides?.size ?: 0) + changes.updated.size
        if (overrideCount > rows * deltaLimits.maxOverrideRatio) return false
        if (prev != null && System.currentTimeMillis() - lineageStartedAt > deltaLimits.maxAgeMs) return false

        // 父行必须先定位到活着的行；定位不了说明数据库里有增量跟不上的变化，交给折叠。
        // 同一批里也可能一次插入一串父目录（配置根重新出现就是这样），批内父行按批内序号定位；
        // 这要求父行排在子行前面（追加顺序与 tin 单调性都依赖这一点）。
        val slotOfAdded = HashMap<Long, Int>(maxOf(16, changes.added.size * 2))
        for ((i, row) in changes.added.withIndex()) slotOfAdded[row.entryId] = i
        val parentOfAdded = IntArray(changes.added.size) { i ->
            val parentId = changes.added[i].parentId
            val batch = slotOfAdded[parentId]
            when {
                parentId == 0L -> -1
                batch != null -> {
                    // 父行必须排在子行前面，否则追加顺序不成立，交给折叠。
                    if (batch >= i) return false
                    baseN + prevTailN + batch
                }
                else -> resolveLive(snap, parentId)
            }
        }
        for (i in parentOfAdded.indices) {
            if (parentOfAdded[i] == -1 && changes.added[i].parentId != 0L) return false
        }

        // 同一批里「删掉再追加同一个 id」是合法用法（改名 / 移动就是这么表达的）；
        // 但没删除就重复追加会让一个 id 在 base 与尾部各活一份，直接判吃不下。
        val replaced = HashSet<Long>(changes.removed.size * 2)
        replaced.addAll(changes.removed)
        for (row in changes.added) {
            if (row.entryId in replaced) continue
            if (resolveLive(snap, row.entryId) >= 0) return false
        }

        // 1) 追加尾部行（就地写进容量空隙，旧快照只读前缀）
        val newTail = appendTail(snap, changes, baseN, prevTailN, parentOfAdded)
        val newTailN = newTail.count

        // 2) 墓碑：单行先落地，再整棵子树（base 用 tin 区间，尾部用尾部区间）
        val deadTins = (prev?.deadTins?.clone() as? BitSet) ?: BitSet(maxOf(64, baseN))
        val deadTail = (prev?.deadTail?.clone() as? BitSet) ?: BitSet()
        for (id in changes.removed) {
            val idx = resolveLive(snap, id)
            if (idx < 0) continue
            if (idx < baseN) deadTins.set(s.tin[idx]) else deadTail.set(idx - baseN)
        }
        var baseSubtreeDied = false
        for ((i, id) in changes.removedSubtrees.withIndex()) {
            val idx = subtreeRows[i]
            if (idx < 0) continue
            if (idx < baseN) {
                deadTins.set(s.tin[idx], s.tout[idx])
                baseSubtreeDied = true
            } else {
                deadTail.set(idx - baseN, newTail.tout[idx - baseN])
            }
        }
        if (baseSubtreeDied) {
            // 挂到被删 base 子树下的尾部行跟着一起死（尾部行不多，一次扫描足够）
            for (t in 0 until newTailN) {
                val ancestor = newTail.baseAncestor[t]
                if (ancestor >= 0 && deadTins.get(s.tin[ancestor])) deadTail.set(t)
            }
        }

        // 3) 目录统计与目录映射就地增量（dirs 是实时视图，这里跟着一起更新）
        val dirIndex = snap.dirDenseIdx as? MutableMap<String, Int>
        val stats = snap.denseStats as? MutableMap<Int, DirStat>
        for ((i, row) in changes.added.withIndex()) {
            if (!row.isDir) continue
            val index = baseN + prevTailN + i
            val path = row.path
            if (path != null) {
                // 目录映射与 dirs 一起维护：生产者随后还会 markDir 覆盖水位，这里先占住路径。
                dirIndex?.put(path, index)
                snap.dirs[path] = Directory(row.entryId, row.mtime)
            }
            stats?.putIfAbsent(index, DirStat())
        }
        // 统计增量必须在写覆盖之前：它要读旧大小，写完之后旧值就没了。
        updateStats(snap, s, newTail, baseN, changes, subtreeRows, parentOfAdded)

        // 4) 覆盖：只有大小/时间变化的行（base 与尾部统一按键记）。
        // 复制一份再写：已发布快照读的是自己那一份，不会看到后来改的大小/时间。
        val overrides: Map<Int, LongArray> = if (changes.updated.isEmpty()) {
            prev?.overrides ?: emptyMap()
        } else {
            val next = HashMap<Int, LongArray>((prev?.overrides?.size ?: 0) + changes.updated.size)
            prev?.overrides?.let(next::putAll)
            for (update in changes.updated) {
                val idx = resolveLive(snap, update[0])
                if (idx < 0) continue
                next[idx] = longArrayOf(update[1], update[2])
            }
            next
        }

        // 5) 尾部排序：上一代有序 run 与本次新行归并
        val order = mergeOrder(s, prev?.order, s.n, newTail, prevTailN, changes.added.size)

        val next = Delta(newTail, deadTins, deadTail, overrides, order)
        for ((i, row) in changes.added.withIndex()) tailById[row.entryId] = prevTailN + i
        // gram 只覆盖 base 行，这一代继续沿用：尾部行由查询整体当候选（见 queryResult）。
        snapshot = Snapshot(s, snap.dirs, snap.dirDenseIdx, snap.denseStats, next, snap.gram)
        stale = false
        staleSinceNanos = 0L
        generation++
        return true
    }

    /** 追加尾部行；容量不够就整体扩一倍并拷贝已用前缀。返回新的尾部结构。 */
    private fun appendTail(
        snap: Snapshot,
        changes: IndexDelta,
        baseN: Int,
        prevTailN: Int,
        parentOfAdded: IntArray,
    ): Tail {
        val prev = snap.delta?.tail
        val add = changes.added.size
        val count = prevTailN + add
        val bytes = changes.added.map { it.name.toByteArray(Charsets.UTF_8) }
        val folded = changes.added.map { if (needsUnicodeFold(it.name)) it.name.lowercase().toByteArray(Charsets.UTF_8) else ByteArray(0) }
        val poolSize = (prev?.nameOff?.get(prevTailN) ?: 0) + bytes.sumOf { it.size }
        val foldSize = (prev?.foldOff?.get(prevTailN) ?: 0) + folded.sumOf { it.size }

        val entryId = growLongs(prev?.entryId, prevTailN, count)
        val parent = growInts(prev?.parent, prevTailN, count)
        val isDir = growBytes(prev?.isDir, prevTailN, count)
        val size = growLongs(prev?.size, prevTailN, count)
        val mtime = growLongs(prev?.mtime, prevTailN, count)
        val tout = growInts(prev?.tout, prevTailN, count)
        val baseAncestor = growInts(prev?.baseAncestor, prevTailN, count)
        val nameOff = growInts(prev?.nameOff, prevTailN + 1, count + 1)
        val namePool = growPool(prev?.namePool, prev?.nameOff?.get(prevTailN) ?: 0, poolSize)
        val foldOff = growInts(prev?.foldOff, prevTailN + 1, count + 1)
        val foldPool = growPool(prev?.foldPool, prev?.foldOff?.get(prevTailN) ?: 0, foldSize)

        var pos = prev?.nameOff?.get(prevTailN) ?: 0
        var fpos = prev?.foldOff?.get(prevTailN) ?: 0
        for ((i, row) in changes.added.withIndex()) {
            val t = prevTailN + i
            val parentIdx = parentOfAdded[i]
            entryId[t] = row.entryId
            parent[t] = parentIdx
            isDir[t] = if (row.isDir) 1 else 0
            size[t] = if (row.isDir) 0 else row.size
            mtime[t] = row.mtime
            baseAncestor[t] = when {
                parentIdx < 0 -> -1
                parentIdx < baseN -> parentIdx
                else -> baseAncestor[parentIdx - baseN]
            }
            tout[t] = t + 1
            nameOff[t] = pos
            System.arraycopy(bytes[i], 0, namePool, pos, bytes[i].size)
            pos += bytes[i].size
            foldOff[t] = fpos
            val fold = folded[i]
            if (fold.isNotEmpty()) {
                System.arraycopy(fold, 0, foldPool, fpos, fold.size)
                fpos += fold.size
            }
            // 祖先的区间上界跟着扩到覆盖这一行（尾部行只追加，祖先序号一定更小）
            var ancestor = parentIdx
            while (ancestor >= baseN) {
                val at = ancestor - baseN
                if (tout[at] < t + 1) tout[at] = t + 1
                ancestor = parent[at]
            }
        }
        nameOff[count] = pos
        foldOff[count] = fpos
        return Tail(count, entryId, parent, isDir, size, mtime, nameOff, namePool,
            foldOff, foldPool, tout, baseAncestor)
    }

    /** 上一代尾部顺序 + 本次新行（先按名字排序）归并成一个新的有序 run。 */
    private fun mergeOrder(
        s: SoA,
        prevOrder: IntArray?,
        baseN: Int,
        tail: Tail,
        prevTailN: Int,
        add: Int,
    ): IntArray {
        val total = prevTailN + add
        if (total == 0) return IntArray(0)
        val fresh = IntArray(add) { baseN + prevTailN + it }
        sortTailFolded(s, tail, fresh, 0, add - 1)
        val previous = prevOrder ?: IntArray(0)
        val merged = IntArray(total)
        var a = 0
        var b = 0
        var out = 0
        while (a < previous.size && b < fresh.size) {
            if (cmpFolded(s, tail, previous[a], fresh[b]) <= 0) merged[out++] = previous[a++] else
                merged[out++] = fresh[b++]
        }
        while (a < previous.size) merged[out++] = previous[a++]
        while (b < fresh.size) merged[out++] = fresh[b++]
        return merged
    }

    /** 尾部行之间的折叠名排序（三路快排，重复名多）。 */
    private fun sortTailFolded(s: SoA, tail: Tail, arr: IntArray, loIn: Int, hiIn: Int) {
        if (loIn >= hiIn) return
        val stack = IntArray(256)
        var sp = 0
        stack[sp++] = loIn; stack[sp++] = hiIn
        while (sp > 0) {
            val hi = stack[--sp]
            val lo = stack[--sp]
            if (lo >= hi) continue
            if (hi - lo < 16) {
                for (i in lo + 1..hi) {
                    val v = arr[i]; var j = i - 1
                    while (j >= lo && cmpFolded(s, tail, arr[j], v) > 0) { arr[j + 1] = arr[j]; j-- }
                    arr[j + 1] = v
                }
                continue
            }
            val pivot = arr[lo + (hi - lo) / 2]
            var lt = lo; var i = lo; var gt = hi
            while (i <= gt) {
                val c = cmpFolded(s, tail, arr[i], pivot)
                if (c < 0) { val t = arr[lt]; arr[lt] = arr[i]; arr[i] = t; lt++; i++ }
                else if (c > 0) { val t = arr[gt]; arr[gt] = arr[i]; arr[i] = t; gt-- }
                else i++
            }
            stack[sp++] = lo; stack[sp++] = lt - 1
            stack[sp++] = gt + 1; stack[sp++] = hi
        }
    }

    /** 目录统计沿 parent 链增量维护；与 `aggregateDirectoryStats` 的结果必须一致。 */
    private fun updateStats(
        snap: Snapshot,
        s: SoA,
        tail: Tail,
        baseN: Int,
        changes: IndexDelta,
        subtreeRows: IntArray,
        parentOfAdded: IntArray,
    ) {
        val stats = snap.denseStats as? MutableMap<Int, DirStat> ?: return
        val prev = snap.delta
        val overrides = prev?.overrides

        fun sizeOf(index: Int): Long {
            if (overrides != null) overrides[index]?.let { return it[0] }
            return if (index < baseN) s.size[index] else tail.size[index - baseN]
        }

        fun bump(from: Int, direct: Int, countDelta: Int, sizeDelta: Long) {
            var v = from
            var first = true
            while (v >= 0) {
                val st = stats[v] ?: DirStat()
                stats[v] = DirStat(
                    st.direct + if (first) direct else 0,
                    st.recCount + countDelta,
                    st.recSize + sizeDelta,
                )
                first = false
                v = if (v < baseN) s.parentId[v] else tail.parent[v - baseN]
            }
        }

        for ((i, row) in changes.added.withIndex()) {
            val parent = parentOfAdded[i]
            if (row.isDir) bump(parent, direct = 1, countDelta = 1, sizeDelta = 0)
            else bump(parent, direct = 1, countDelta = 1, sizeDelta = row.size)
        }
        for (id in changes.removed) {
            val idx = resolveLive(snap, id)
            if (idx < 0) continue
            val isDir = idx < baseN && s.isDir[idx].toInt() == 1 ||
                idx >= baseN && tail.isDir[idx - baseN].toInt() == 1
            val parent = if (idx < baseN) s.parentId[idx] else tail.parent[idx - baseN]
            // 单行删除只减「这一行」：整棵子树消失是 removedSubtrees 那一段的事（见下）。
            // 改名 / 移动就是这样把一行连同子树重新追加一遍的：旧行各自减 1、新行各自加 1，
            // 祖先的聚合值净变化为 0；如果这里按整棵子树减，聚合值会少掉整棵树。
            if (isDir) {
                bump(parent, direct = -1, countDelta = -1, sizeDelta = 0)
                stats.remove(idx)
            } else {
                bump(parent, direct = -1, countDelta = -1, sizeDelta = -sizeOf(idx))
            }
        }
        for (i in subtreeRows.indices) {
            val idx = subtreeRows[i]
            if (idx < 0) continue
            val parent = if (idx < baseN) s.parentId[idx] else tail.parent[idx - baseN]
            val st = stats[idx] ?: DirStat()
            bump(parent, direct = -1, countDelta = -(st.recCount + 1), sizeDelta = -st.recSize)
            stats.remove(idx)
        }
        for (update in changes.updated) {
            val idx = resolveLive(snap, update[0])
            if (idx < 0) continue
            val isDir = idx < baseN && s.isDir[idx].toInt() == 1 ||
                idx >= baseN && tail.isDir[idx - baseN].toInt() == 1
            if (isDir) continue
            val old = sizeOf(idx)
            val delta = update[1] - old
            if (delta == 0L) continue
            val parent = if (idx < baseN) s.parentId[idx] else tail.parent[idx - baseN]
            bump(parent, direct = 0, countDelta = 0, sizeDelta = delta)
        }
    }

    /** 数据库 id → 活着的虚拟下标；找不到（或那一行已经是墓碑）返回 -1。 */
    private fun resolveLive(snap: Snapshot, id: Long): Int {
        val s = snap.soa ?: return -1
        val tail = snap.delta?.tail
        if (tail != null) {
            val t = tailById[id]
            if (t != null && t < tail.count) {
                return if (snap.delta!!.deadTail.get(t)) -1 else s.n + t
            }
        }
        val base = findDenseEntry(s.entryId, s.n, id)
        if (base >= 0) {
            val dead = snap.delta?.deadTins?.get(s.tin[base]) ?: false
            return if (dead) -1 else base
        }
        return -1
    }

    private fun tailLimit(rows: Int): Int = maxOf(deltaLimits.maxTail, rows / 8)

    private fun tombstoneLimit(rows: Int): Int = maxOf(deltaLimits.maxTombstones, rows / 16)

    // ---------- 数组扩容（追加用：容量够就原地写，旧快照只读前缀） ----------

    private fun growLongs(old: LongArray?, used: Int, need: Int): LongArray {
        if (old != null && need <= old.size) return old
        val next = LongArray(maxOf(need, (old?.size ?: 0) * 3 / 2 + 8))
        if (old != null) System.arraycopy(old, 0, next, 0, used)
        return next
    }

    private fun growInts(old: IntArray?, used: Int, need: Int): IntArray {
        if (old != null && need <= old.size) return old
        val next = IntArray(maxOf(need, (old?.size ?: 0) * 3 / 2 + 8))
        if (old != null) System.arraycopy(old, 0, next, 0, used)
        return next
    }

    private fun growBytes(old: ByteArray?, used: Int, need: Int): ByteArray {
        if (old != null && need <= old.size) return old
        val next = ByteArray(maxOf(need, (old?.size ?: 0) * 3 / 2 + 8))
        if (old != null) System.arraycopy(old, 0, next, 0, used)
        return next
    }

    private fun growPool(old: ByteArray?, used: Int, need: Int): ByteArray {
        if (old != null && need <= old.size) return old
        val next = ByteArray(maxOf(need, (old?.size ?: 0) * 3 / 2 + 32))
        if (old != null) System.arraycopy(old, 0, next, 0, used)
        return next
    }

    // ---------- 比较器 ----------

    private fun emptySnapshot() = Snapshot(null, ConcurrentHashMap(), emptyMap(), emptyMap())

    /** 精确逐字节比较（去重用——大小写敏感，Tencent ≠ tencent） */
    private fun cmpNameExact(s: SoA, x: Int, y: Int): Boolean {
        val ax = s.nameOff[x + 1] - s.nameOff[x]
        val ay = s.nameOff[y + 1] - s.nameOff[y]
        if (ax != ay) return false
        var i = s.nameOff[x]
        var j = s.nameOff[y]
        val end = i + ax
        while (i < end) {
            if (s.namePool[i] != s.namePool[j]) return false
            i++; j++
        }
        return true
    }

    /**
     * 给小写形式不能靠 ASCII 折叠得到的名字（带非 ASCII 字母的）存一份小写字节。
     * 查询词是按 Unicode 规则转小写的，名字上只做 ASCII 折叠的话，Ü、Ж 这类大写字母永远对不上。
     */
    private fun buildFoldPool(s: SoA) {
        val unique = s.nameOff.size - 1
        val off = IntArray(unique + 1)
        var pool = ByteArray(256)
        var pos = 0
        for (u in 0 until unique) {
            val a = s.nameOff[u]
            val name = String(s.namePool, a, s.nameOff[u + 1] - a, Charsets.UTF_8)
            if (needsUnicodeFold(name)) {
                val bytes = name.lowercase().toByteArray(Charsets.UTF_8)
                if (pos + bytes.size > pool.size) {
                    pool = pool.copyOf(maxOf(pos + bytes.size, pool.size * 3 / 2))
                }
                bytes.copyInto(pool, pos)
                pos += bytes.size
            }
            off[u + 1] = pos
        }
        s.foldPool = pool.copyOf(pos)
        s.foldOff = off
    }

    /** 折叠字节序比较 name(x) vs name(y) */
    private fun cmpName(s: SoA, x: Int, y: Int): Int {
        val pool = s.namePool
        var a = s.nameOff[x]; var b = s.nameOff[y]
        val ax = s.nameOff[x + 1]; val bx = s.nameOff[y + 1]
        while (a < ax && b < bx) {
            var c1 = pool[a].toInt() and 0xFF
            var c2 = pool[b].toInt() and 0xFF
            if (c1 in 0x41..0x5A) c1 += 32
            if (c2 in 0x41..0x5A) c2 += 32
            if (c1 != c2) return c1 - c2
            a++; b++
        }
        return (ax - a) - (bx - b)
    }

    /**
     * 折叠字节序比较，两侧可以是 base 行或尾部行（虚拟下标）。
     * base 用去重后的名字池，尾部用尾部名字池，规则与 `cmpName` 完全一致，
     * 归并出来的顺序才和整份重建一致。
     */
    private fun cmpFolded(s: SoA, tail: Tail?, x: Int, y: Int): Int {
        val baseN = s.n
        val pa: ByteArray
        val pb: ByteArray
        var a: Int
        var b: Int
        val ax: Int
        val bx: Int
        if (x < baseN) {
            val ref = s.nameRef[x]
            pa = s.namePool
            a = s.nameOff[ref]
            ax = s.nameOff[ref + 1]
        } else {
            val t = x - baseN
            pa = tail!!.namePool
            a = tail.nameOff[t]
            ax = tail.nameOff[t + 1]
        }
        if (y < baseN) {
            val ref = s.nameRef[y]
            pb = s.namePool
            b = s.nameOff[ref]
            bx = s.nameOff[ref + 1]
        } else {
            val t = y - baseN
            pb = tail!!.namePool
            b = tail.nameOff[t]
            bx = tail.nameOff[t + 1]
        }
        while (a < ax && b < bx) {
            var c1 = pa[a].toInt() and 0xFF
            var c2 = pb[b].toInt() and 0xFF
            if (c1 in 0x41..0x5A) c1 += 32
            if (c2 in 0x41..0x5A) c2 += 32
            if (c1 != c2) return c1 - c2
            a++; b++
        }
        return (ax - a) - (bx - b)
    }

    /** 三路快排（重复名多，三路划分显著减少比较） */
    private fun poolSort(s: SoA, arr: IntArray, loIn: Int, hiIn: Int) {
        val stack = IntArray(4096)
        var sp = 0
        stack[sp++] = loIn; stack[sp++] = hiIn
        while (sp > 0) {
            val hi = stack[--sp]
            val lo = stack[--sp]
            if (lo >= hi) continue
            if (hi - lo < 24) {
                for (i in lo + 1..hi) {
                    val v = arr[i]; var j = i - 1
                    while (j >= lo && cmpName(s, arr[j], v) > 0) { arr[j + 1] = arr[j]; j-- }
                    arr[j + 1] = v
                }
                continue
            }
            val pivot = arr[lo + (hi - lo) / 2]
            var lt = lo; var i = lo; var gt = hi
            while (i <= gt) {
                val c = cmpName(s, arr[i], pivot)
                if (c < 0) { val t = arr[lt]; arr[lt] = arr[i]; arr[i] = t; lt++; i++ }
                else if (c > 0) { val t = arr[gt]; arr[gt] = arr[i]; arr[i] = t; gt-- }
                else i++
            }
            if (lt - lo > hi - gt) {
                stack[sp++] = lo; stack[sp++] = lt - 1
                stack[sp++] = gt + 1; stack[sp++] = hi
            } else {
                stack[sp++] = gt + 1; stack[sp++] = hi
                stack[sp++] = lo; stack[sp++] = lt - 1
            }
        }
    }
}

/**
 * 虚拟下标读穿透：base 行在 [0, baseN)，尾部行在 [baseN, baseN + tailN)。
 * 不依赖 SearchIndex 实例状态，桌面 wire、测试与索引内部都能直接用。
 */
internal object IndexRows {
    fun rowCount(snap: SearchIndex.Snapshot): Int = snap.rowCount

    fun isAlive(snap: SearchIndex.Snapshot, index: Int): Boolean {
        val s = snap.soa ?: return false
        val d = snap.delta ?: return true
        return if (index < s.n) !d.deadTins.get(s.tin[index]) else !d.deadTail.get(index - s.n)
    }

    /** 名字所在的字节池：base 用去重名池，尾部用尾部名池。 */
    fun namePool(snap: SearchIndex.Snapshot, index: Int): ByteArray {
        val s = snap.soa ?: return ByteArray(0)
        if (index < s.n) return s.namePool
        return snap.delta!!.tail.namePool
    }

    fun nameStart(snap: SearchIndex.Snapshot, index: Int): Int {
        val s = snap.soa ?: return 0
        if (index < s.n) return s.nameOff[s.nameRef[index]]
        return snap.delta!!.tail.nameOff[index - s.n]
    }

    fun nameEnd(snap: SearchIndex.Snapshot, index: Int): Int {
        val s = snap.soa ?: return 0
        if (index < s.n) {
            val ref = s.nameRef[index]
            return s.nameOff[ref + 1]
        }
        return snap.delta!!.tail.nameOff[index - s.n + 1]
    }

    fun entryId(snap: SearchIndex.Snapshot, index: Int): Long {
        val s = snap.soa ?: return 0
        return if (index < s.n) s.entryId[index] else snap.delta!!.tail.entryId[index - s.n]
    }

    fun isDir(snap: SearchIndex.Snapshot, index: Int): Boolean {
        val s = snap.soa ?: return false
        return if (index < s.n) s.isDir[index].toInt() == 1 else
            snap.delta!!.tail.isDir[index - s.n].toInt() == 1
    }

    fun size(snap: SearchIndex.Snapshot, index: Int): Long {
        val s = snap.soa ?: return 0
        snap.delta?.overrides?.let { overrides -> overrides[index]?.let { return it[0] } }
        return if (index < s.n) s.size[index] else snap.delta!!.tail.size[index - s.n]
    }

    fun mtime(snap: SearchIndex.Snapshot, index: Int): Long {
        val s = snap.soa ?: return 0
        snap.delta?.overrides?.let { overrides -> overrides[index]?.let { return it[1] } }
        return if (index < s.n) s.mtime[index] else snap.delta!!.tail.mtime[index - s.n]
    }

    /** 父行的数据库 id；根返回 0。 */
    fun parentEntryId(snap: SearchIndex.Snapshot, index: Int): Long {
        val parent = parent(snap.soa!!, snap.delta?.tail, index)
        return if (parent < 0) 0 else entryId(snap, parent)
    }

    fun name(snap: SearchIndex.Snapshot, index: Int): String =
        nameAt(snap.soa!!, snap.delta?.tail, index)

    fun path(snap: SearchIndex.Snapshot, index: Int): String =
        pathOfNative(snap.soa!!, snap.delta?.tail, index)

    fun parent(s: SearchIndex.SoA, tail: SearchIndex.Tail?, index: Int): Int =
        if (index < s.n) s.parentId[index] else tail!!.parent[index - s.n]

    fun nameAt(s: SearchIndex.SoA, tail: SearchIndex.Tail?, index: Int): String {
        if (index < s.n) {
            val ref = s.nameRef[index]
            val a = s.nameOff[ref]
            return String(s.namePool, a, s.nameOff[ref + 1] - a, Charsets.UTF_8)
        }
        val t = index - s.n
        val a = tail!!.nameOff[t]
        return String(tail.namePool, a, tail.nameOff[t + 1] - a, Charsets.UTF_8)
    }

    fun pathOfNative(s: SearchIndex.SoA, tail: SearchIndex.Tail?, index: Int): String {
        val parts = ArrayList<String>(16)
        var i = index
        while (i >= 0) {
            parts.add(nameAt(s, tail, i))
            i = parent(s, tail, i)
        }
        parts.reverse()
        return "/" + parts.joinToString("/")
    }
}

/** 这个名字转小写后，是否含有靠 ASCII 折叠得不到的字节，也就是带非 ASCII 的大小写字母。 */
internal fun needsUnicodeFold(name: String): Boolean = name.lowercase() != asciiLower(name)

private fun asciiLower(name: String): String = buildString(name.length) {
    for (c in name) append(if (c in 'A'..'Z') (c.code + 32).toChar() else c)
}

/** 在 pool[a, b) 里找 tok。[fold] 为 true 时把 pool 里的 A–Z 当成小写来比。 */
internal fun bytesContain(pool: ByteArray, a: Int, b: Int, tok: ByteArray, fold: Boolean): Boolean {
    val tlen = tok.size
    if (tlen > b - a) return false
    outer@ for (start in a..b - tlen) {
        for (k in 0 until tlen) {
            var c1 = pool[start + k].toInt() and 0xFF
            val c2 = tok[k].toInt() and 0xFF
            if (fold && c1 in 0x41..0x5A) c1 += 32
            if (c1 != c2) continue@outer
        }
        return true
    }
    return false
}
