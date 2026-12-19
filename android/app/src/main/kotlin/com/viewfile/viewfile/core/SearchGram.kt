package com.viewfile.viewfile.core

import java.util.BitSet

/**
 * 名字 gram 索引：给查询提供「候选行集合」，真正的匹配仍然走 [SearchIndex] 里的字节比较。
 *
 * 为什么要它：44 万条时每敲一个键都要把整份索引扫一遍（`d` 236,411 命中 49.2 ms、
 * `doc` 63.1 ms），而绝大多数行根本不可能是命中。这里给「折叠后的名字」建两样东西：
 *
 * - **字节位图**：256 个 BitSet，行级记录「名字里出现过这个字节」，1–2 字节的短词直接用它；
 * - **trigram 倒排**：3 字节组合 → 行号列表，按名字序（sortIdx 序）追加，3 字节以上的词用它。
 *
 * 候选集合永远是「命中」的超集：名字里含某个 token，就必然含它的每个 3 字节切片、每个字节，
 * 所以先按 gram 收窄再跑精确比较，命中集合与顺序都不会变。只有取不到候选时才退回全扫
 * （见 [plan] 的返回值：null = 回退，空 BitSet = 肯定没有命中，是一种便宜的有效结果）。
 *
 * **尺寸**（44 万行、唯一名约 30 万、平均折叠名长约 14 字节估）：
 * - trigram 倒排约 360 万条 × 4 字节 ≈ 14 MB（行号按行计约 1.5 倍 ≈ 21 MB）；
 * - 字节位图：实际出现的字节约 150–200 个 × 44 万位 ≈ 8–11 MB（最多 256 × 44 万位 ≈ 14 MB）；
 * - HashMap 与列表对象约 5–8 MB。合计 25–40 MB，在 30–60 MB 的预算内。
 * - JVM 上临时量过（20 万行合成数据，只作相对参考）：20 万行建 gram 的额外耗时约 25%，
 *   `estimatedBytes` 约 12–15 MB；真机数字以设备实测为准。
 *
 * **增量边界**：尾部行不进 gram（`applyDelta` 只追加行、不重建 gram），查询把整个尾部当候选
 * （尾部有折叠阈值兜着，最多占 1/8 行）。这样 gram 在一代之内完全只读，搜索线程不必加锁；
 * 旧的钉住快照读同一份 gram 也安全（它只会看到多出来的、自己根本没有的行号）。
 */
internal class SearchGram(val rowCapacity: Int) {
    private val byteRows = arrayOfNulls<BitSet>(256)
    private val trigramRows = HashMap<Int, IntList>(4096)
    private var bitmapCount = 0
    private var postingCount = 0

    /**
     * 加入一组同名行（同名的行在 sortIdx 里相邻，所以名字只折一次）。
     * [folded] 是折叠后的名字字节，长度由 [foldedSize] 给出（缓冲区可以复用来省内存）。
     */
    fun addRows(rows: IntArray, count: Int, folded: ByteArray, foldedSize: Int) {
        for (i in 0 until count) {
            val row = rows[i]
            for (k in 0 until foldedSize) {
                val b = folded[k].toInt() and 0xFF
                val bits = byteRows[b] ?: BitSet(rowCapacity).also {
                    byteRows[b] = it
                    bitmapCount++
                }
                bits.set(row)
            }
        }
        if (foldedSize < 3) return
        for (k in 0..foldedSize - 3) {
            val key = trigramKey(folded, k)
            val list = trigramRows[key] ?: IntList(count).also { trigramRows[key] = it }
            for (i in 0 until count) list.add(rows[i])
            postingCount += count
        }
    }

    /**
     * 给一组查询词挑候选集合。
     *
     * 返回 null = 这条查询加速不了，调用方退回全扫（空查询列目录、含通配/正则元字符、
     * gram 索引不存在等）；返回空 BitSet = 有某个 gram 在索引里根本不存在，肯定没有命中。
     * 只用一个 token（最长、理论上最挑得出候选的那个）生成候选，其余 token 交给精确比较——
     * 这样既不用为多 token 做集合求交，也不会漏掉任何命中。
     */
    fun plan(tokens: List<ByteArray>): BitSet? {
        if (tokens.isEmpty() || rowCapacity <= 0) return null
        var longest: ByteArray? = null
        for (token in tokens) {
            // 现在搜索语法是纯字面量子串；哪天支持通配/正则，gram 候选就不再是超集了，宁可回退。
            if (SearchGramText.hasWildcard(token)) return null
            val folded = SearchGramText.foldToken(token)
            if (folded.isEmpty()) return null
            if (longest == null || folded.size > longest.size) longest = folded
        }
        val folded = longest ?: return null
        return candidates(folded)
    }

    fun stats(): SearchGramStats = SearchGramStats(
        rows = rowCapacity,
        byteBitmaps = bitmapCount,
        trigrams = trigramRows.size,
        postings = postingCount,
    )

    private fun candidates(folded: ByteArray): BitSet {
        if (folded.size >= 3) {
            // 取这条 token 里最稀有的 trigram：只要它不在索引里，这条 token 就不可能命中。
            var rarest: IntList? = null
            for (k in 0..folded.size - 3) {
                val list = trigramRows[trigramKey(folded, k)] ?: return BitSet(rowCapacity)
                if (rarest == null || list.size < rarest.size) rarest = list
            }
            val bits = BitSet(rowCapacity)
            val rows = rarest ?: return bits
            for (i in 0 until rows.size) bits.set(rows.array[i])
            // 再用首字节位图剪一遍：token 的首字节必须出现在名字里（对 3 字节以上同样成立）。
            return pruneByByte(bits, folded[0])
        }
        if (folded.size == 2) {
            val first = byteRows[folded[0].toInt() and 0xFF] ?: return BitSet(rowCapacity)
            val second = byteRows[folded[1].toInt() and 0xFF] ?: return BitSet(rowCapacity)
            val bits = first.clone() as BitSet
            bits.and(second)
            return bits
        }
        val single = byteRows[folded[0].toInt() and 0xFF] ?: return BitSet(rowCapacity)
        return single.clone() as BitSet
    }

    private fun pruneByByte(bits: BitSet, b: Byte): BitSet {
        val bytes = byteRows[b.toInt() and 0xFF]
        if (bytes == null) {
            bits.clear()
        } else {
            bits.and(bytes)
        }
        return bits
    }

    private fun trigramKey(folded: ByteArray, start: Int): Int =
        ((folded[start].toInt() and 0xFF) shl 16) or
            ((folded[start + 1].toInt() and 0xFF) shl 8) or
            (folded[start + 2].toInt() and 0xFF)
}

/** gram 索引的规模，测试与诊断用（也用来核对注释里的内存估算）。 */
internal data class SearchGramStats(
    val rows: Int,
    val byteBitmaps: Int,
    val trigrams: Int,
    val postings: Int,
) {
    /** trigram 倒排（4 字节/条）+ 字节位图（位/行）+ 每个 trigram 约 56 字节的容器开销。 */
    val estimatedBytes: Long
        get() = postingCountBytes + bitmapBytes + trigrams * 56L

    private val postingCountBytes: Long get() = postings.toLong() * 4L
    private val bitmapBytes: Long get() = byteBitmaps.toLong() * ((rows.toLong() + 7L) / 8L)
}

/** 最小的可增长 int 列表：trigram 倒排只要追加与遍历，不需要装箱。 */
internal class IntList(capacity: Int = 4) {
    var array = IntArray(maxOf(1, capacity))
        private set
    var size = 0
        private set

    fun add(value: Int) {
        if (size == array.size) array = array.copyOf(maxOf(8, array.size * 2))
        array[size++] = value
    }
}

/** 折叠规则：与 [SearchIndex] 里名字侧的大小写折叠保持同一套语义（gram 才能当候选超集）。 */
internal object SearchGramText {
    /**
     * 含通配/正则元字符的 token 不走 gram：现在的搜索是纯字面量子串，这些字符只是普通字节，
     * 但一旦将来支持通配或正则，gram 候选就不再是命中的超集了，保守回退全扫。
     */
    fun hasWildcard(token: ByteArray): Boolean {
        for (b in token) {
            val c = b.toInt() and 0xFF
            if (c == '*'.code || c == '?'.code || c == '['.code || c == ']'.code || c == '\\'.code) {
                return true
            }
        }
        return false
    }

    /** 查询词/名字的折叠：有非 ASCII 大小写字母时按 Unicode 小写，否则只折 ASCII 大写。 */
    fun foldToken(token: ByteArray): ByteArray {
        val text = String(token, Charsets.UTF_8)
        return if (needsUnicodeFold(text)) text.lowercase().toByteArray(Charsets.UTF_8)
        else asciiLowerBytes(token, 0, token.size)
    }

    fun foldText(text: String): ByteArray {
        val bytes = text.toByteArray(Charsets.UTF_8)
        return if (needsUnicodeFold(text)) text.lowercase().toByteArray(Charsets.UTF_8)
        else asciiLowerBytes(bytes, 0, bytes.size)
    }

    fun asciiLowerBytes(src: ByteArray, from: Int, to: Int): ByteArray {
        val out = ByteArray(to - from)
        for (i in from until to) {
            val c = src[i].toInt() and 0xFF
            out[i - from] = if (c in 0x41..0x5A) (c + 32).toByte() else src[i]
        }
        return out
    }
}
