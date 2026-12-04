package com.viewfile.viewfile.core

import android.database.sqlite.SQLiteDatabase
import android.util.Log
import java.util.concurrent.ConcurrentHashMap

/**
 * 内存索引 v4（SoA，紧凑结构）：以“名字池 + 平行数组”取代逐条目对象模型，
 * 135 万条内存从 ~630MB 降到 ~180MB 量级。
 *
 * - namePool: 全部条目名的 UTF-8 拼接（保留原大小写），匹配用折叠字节比较
 * - tin/tout: DFS 欧拉区间——“是否在目录 X 子树下”为 O(1) 区间判断
 * - sortIdx: 按名（不分大小写）排序的密集下标排列，查询按序取前 N
 * - 路径不驻留：结果与目录映射按需沿 parent 链重建
 */
class SearchIndex {
    /** 命中投影：密集下标，属性经访问器读取 */
    class Hit internal constructor(val idx: Int, internal val owner: Snapshot)

    /** 目录统计：直接子项数 / 递归条数 / 递归总大小 */
    class DirStat(val direct: Int = 0, val recCount: Int = 0, val recSize: Long = 0)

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

    /** 搜索路径和目录区间随 SoA 发布，写入侧目录状态可在两次发布之间更新。 */
    internal class Snapshot(
        val soa: SoA?,
        val dirs: ConcurrentHashMap<String, Directory>,
        val dirDenseIdx: Map<String, Int>,
        val denseStats: Map<Int, DirStat>
    )

    @Volatile private var snapshot = emptySnapshot()

    internal fun publishedRows(): SoA? = snapshot.soa

    fun size() = snapshot.soa?.n ?: 0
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
        val descendants = if (prefix.endsWith("/")) prefix else "$prefix/"
        snapshot.dirs.keys.removeIf { it == prefix || it.startsWith(descendants) }
    }

    fun pruneDirMapsAll(prefixes: List<String>) {
        if (prefixes.isEmpty()) return
        if (prefixes.size == 1) {
            pruneDirMaps(prefixes.single())
            return
        }
        val removed = prefixes.toHashSet()
        snapshot.dirs.keys.removeIf { path ->
            var ancestor = path
            while (ancestor !in removed && ancestor != "/") {
                ancestor = ancestor.substringBeforeLast('/').ifEmpty { "/" }
            }
            ancestor in removed
        }
    }

    fun markDir(path: String, id: Long, mtime: Long) {
        snapshot.dirs[path] = Directory(id, mtime)
    }

    // ---------- 结果访问器 ----------

    fun nameOf(h: Hit): String {
        val s = h.owner.soa ?: return ""
        val r = s.nameRef[h.idx]
        val a = s.nameOff[r]
        return String(s.namePool, a, s.nameOff[r + 1] - a, Charsets.UTF_8)
    }

    fun isDirOf(h: Hit): Boolean = h.owner.soa!!.isDir[h.idx].toInt() == 1
    fun sizeOf(h: Hit): Long = h.owner.soa!!.size[h.idx]
    fun mtimeOf(h: Hit): Long = h.owner.soa!!.mtime[h.idx]
    fun idOf(h: Hit): Long = h.owner.soa!!.entryId[h.idx]

    /** 沿 parent 链重建完整显示路径 */
    fun pathOf(h: Hit): String {
        val s = h.owner.soa ?: return ""
        return pathOfIdx(s, h.idx)
    }

    private fun pathOfIdx(s: SoA, idx: Int): String {
        val parts = ArrayList<String>(16)
        var i = idx
        while (i >= 0) {
            val r = s.nameRef[i]
            val a = s.nameOff[r]
            parts.add(String(s.namePool, a, s.nameOff[r + 1] - a, Charsets.UTF_8))
            i = s.parentId[i]
        }
        parts.reverse()
        return "/" + parts.joinToString("/")
    }

    // ---------- 载入 ----------

    internal fun publish(prepared: Snapshot): Int {
        snapshot = prepared
        return prepared.soa?.n ?: 0
    }

    internal fun isCurrent(result: QueryResult): Boolean = result.snap === snapshot

    /** 调用方串行化写入，让构建期间的各段读取看到同一个数据库状态。 */
    internal fun prepare(db: SQLiteDatabase): Snapshot {
        val t0 = System.currentTimeMillis()
        val total = db.rawQuery("SELECT COUNT(*) FROM entry", null).use { c ->
            if (c.moveToFirst()) c.getInt(0) else 0
        }
        if (total == 0) return emptySnapshot()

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
        val uniqBytes = upos
        s.namePool = uniq.copyOf(upos)
        s.nameOff = uniqOff.copyOf(uc + 1)
        s.nameRef = nameRef
        s.sortIdx = order
        buildFoldPool(s)

        // 目录映射 + 统计全部构建在局部变量中，完成前不触碰当前服务代际。
        val directories = ConcurrentHashMap<String, Directory>()
        val newDirDenseIdx = HashMap<String, Int>()
        for (i in 0 until dense) {
            if (s.isDir[i].toInt() != 1) continue
            val path = pathOfIdx(s, i)
            directories[path] = Directory(s.entryId[i], reconciled[i] ?: s.mtime[i])
            newDirDenseIdx[path] = i
        }
        val aggregate = aggregateDirectoryStats(s.parentId, s.isDir, s.size, s.tin)
        val newDenseStats = HashMap<Int, DirStat>(aggregate.size)
        for ((idx, st) in aggregate) {
            newDenseStats[idx] = DirStat(st.direct, st.recursiveCount, st.recursiveSize)
        }

        // 所有数组、排序、名字池、目录映射与统计均已就绪；一次 volatile 发布。
        Log.i("ViewFile/Scan",
            "SoA built: $dense entries, ${uc} uniq names, pool ${(uniqBytes shr 10)}KB, " +
                    "${System.currentTimeMillis() - t0}ms")
        return Snapshot(s, directories, newDirDenseIdx, newDenseStats)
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
        val s = r.snap.soa ?: return emptyList()
        val out = ArrayList<String>(r.ids.size)
        for (i in r.ids) out.add(pathOfIdx(s, i))
        return out
    }

    /** 会话排序：name=序号反转；size/time=并行数组比较排序 */
    fun sortResult(r: QueryResult, key: String, desc: Boolean) {
        val s = r.snap.soa ?: return
        when (key) {
            "name" -> if (desc) r.ids.reverse()
            "size" -> {
                val boxed = r.ids.toTypedArray()
                boxed.sortWith { x, y -> s.size[x].compareTo(s.size[y]) }
                for (i in boxed.indices) r.ids[i] = boxed[i]
                if (desc) r.ids.reverse()
            }
            "time" -> {
                val boxed = r.ids.toTypedArray()
                boxed.sortWith { x, y -> s.mtime[x].compareTo(s.mtime[y]) }
                for (i in boxed.indices) r.ids[i] = boxed[i]
                if (desc) r.ids.reverse()
            }
        }
    }

    /** 分类缓存（按快照代计算一次）：0 其他 1 图 2 视 3 音 4 文档 5 APK 6 压缩 */
    @Volatile private var catGen: Snapshot? = null
    @Volatile private var catArr: ByteArray? = null

    private fun categoryArray(snap: Snapshot): ByteArray? {
        val s = snap.soa ?: return null
        if (catGen === snap && catArr != null) return catArr
        val arr = ByteArray(s.n)
        for (i in 0 until s.n) {
            val ref = s.nameRef[i]
            val a = s.nameOff[ref]
            val name = String(s.namePool, a, s.nameOff[ref + 1] - a, Charsets.UTF_8)
            arr[i] = FileCategories.ofName(name)
        }
        catGen = snap
        catArr = arr
        return arr
    }

    /**
     * 多关键词 AND 折叠子串匹配；scopes 非空时用欧拉区间 O(1) 过滤。
     * 支持 >10mb / 1mb..50mb / >2024-01-01 / today 等语法 token 与 category 类型过滤。
     * 空关键词 + scopes = 列出范围内条目；按 sortIdx 序。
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
        caseSensitive: Boolean = false
    ): QueryResult {
        val snap = snapshot
        val s = snap.soa ?: return QueryResult(snap, IntArray(0), 0)
        val n = s.n
        if (n == 0) return QueryResult(snap, IntArray(0), 0)

        val normalizedScopes = scopes?.filter { it.startsWith('/') }?.map(::normalizeIndexedDirectory)
        val intervals = normalizedScopes?.takeUnless { "/" in it }?.mapNotNull { path ->
            val idx = snap.dirDenseIdx[path] ?: return@mapNotNull null
            intArrayOf(s.tin[idx], s.tout[idx])
        }
        if (intervals != null && intervals.isEmpty()) return QueryResult(snap, IntArray(0), 0)
        val hasScope = intervals != null

        val f = SearchQueryParser.parse(raw)
        // 大小写敏感时保留原始大小写（折叠在比较期做，不在分词期破坏）
        val q = if (caseSensitive) f.text.trim() else f.text.trim().lowercase()
        val tokens = q.split(' ', '\t').filter { it.isNotEmpty() }
            .map { it.toByteArray(Charsets.UTF_8) }
        val wantCat = FileCategories.idOf(category)
        val cats = if (wantCat != 0.toByte()) categoryArray(snap) else null
        var ids = IntArray(64)
        var hits = 0
        var total = 0

        fun nameContains(i: Int, tok: ByteArray): Boolean {
            val r = s.nameRef[i]
            val useFold = !caseSensitive && s.foldOff.isNotEmpty() && s.foldOff[r + 1] > s.foldOff[r]
            // 有 Unicode 小写形式的名字直接和已经转成小写的查询词比字节。
            val pool = if (useFold) s.foldPool else s.namePool
            val a = if (useFold) s.foldOff[r] else s.nameOff[r]
            val b = if (useFold) s.foldOff[r + 1] else s.nameOff[r + 1]
            return bytesContain(pool, a, b, tok, fold = !caseSensitive && !useFold)
        }

        fun inScope(i: Int) = !hasScope || run {
            val t = s.tin[i]
            intervals!!.any { t >= it[0] && t < it[1] }
        }

        fun isDotName(i: Int): Boolean {
            val r = s.nameRef[i]
            val a = s.nameOff[r]
            return a < s.nameOff[r + 1] && s.namePool[a] == '.'.code.toByte()
        }

        fun matches(i: Int): Boolean {
            if (hasScope && !inScope(i)) return false
            if (hideDot && isDotName(i)) return false
            for (tok in tokens) {
                if (!nameContains(i, tok)) return false
            }
            if (f.sizeMin != null && s.size[i] < f.sizeMin!!) return false
            if (f.sizeMax != null && s.size[i] > f.sizeMax!!) return false
            if (f.timeMin != null && s.mtime[i] < f.timeMin!!) return false
            if (f.timeMax != null && s.mtime[i] >= f.timeMax!!) return false
            if (cats != null && cats[i] != wantCat) return false
            return true
        }

        val order = s.sortIdx
        val seq: IntIterator = if (order != null) {
            object : IntIterator() {
                var p = 0
                override fun hasNext() = p < order.size
                override fun nextInt() = order[p++]
            }
        } else {
            object : IntIterator() {
                var p = 0
                override fun hasNext() = p < n
                override fun nextInt() = p++
            }
        }

        if (q.isEmpty() && !hasScope && !f.hasRange && cats == null) {
            return QueryResult(snap, IntArray(0), 0)
        }
        while (seq.hasNext()) {
            val i = seq.nextInt()
            if (matches(i)) {
                total++
                if (hits < limit) {
                    if (hits == ids.size) ids = ids.copyOf(ids.size * 2)
                    ids[hits++] = i
                }
            }
        }
        return QueryResult(snap, ids.copyOf(hits), total)
    }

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
