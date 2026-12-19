package com.viewfile.viewfile.core

import java.io.BufferedOutputStream
import java.io.OutputStream
import java.util.zip.GZIPOutputStream

internal data class DesktopIndexFrame(
    val mode: String,
    val epoch: String,
    val revision: Long,
    val base: Long = 0,
    val entries: Int = 0,
    val rows: SearchIndex.SoA? = null,
    /** 带增量的快照：full 帧按虚拟下标逐行读，跳过墓碑，`entries` 就是活条目数。 */
    val snap: SearchIndex.Snapshot? = null,
    val changes: List<DesktopRowChange>? = null,
    val error: String? = null,
    /** 手机侧只读状态（深度索引 / 系统分区 / 紧凑数据库 / root / 存储权限 / 监听模式），随每个帧下发。 */
    val settings: Map<String, Any?>? = null,
)

internal fun desktopParentId(rows: SearchIndex.SoA, row: Int): Long =
    rows.parentId[row].let { if (it < 0) 0 else rows.entryId[it] }

/** Writes the compact wire projection straight from the UTF-8 name pool. */
internal object DesktopIndexWire {
    fun write(output: OutputStream, frame: DesktopIndexFrame) {
        BufferedOutputStream(GZIPOutputStream(output, 32 * 1024), 64 * 1024).use { buffer ->
            Writer(buffer).write(frame)
        }
    }

    private class Writer(private val output: OutputStream) {
    /**
     * full 帧头里声明的条目数必须**等于实际写出的行数**：桌面端按这个数校验传输完整性，
     * 而写行时会跳过「父行不在这一帧里」的孤儿行，所以这里提前数一遍（判定与写行完全一致）。
     */
    private fun frameEntries(frame: DesktopIndexFrame): Int {
        val snap = frame.snap ?: return frame.entries
        val alive = HashSet<Long>(snap.rowCount * 2)
        for (i in 0 until snap.rowCount) {
            if (IndexRows.isAlive(snap, i)) alive.add(IndexRows.entryId(snap, i))
        }
        var count = 0
        for (i in 0 until snap.rowCount) {
            if (!IndexRows.isAlive(snap, i)) continue
            val parent = IndexRows.parentEntryId(snap, i)
            if (parent != 0L && parent !in alive) continue
            count++
        }
        return count
    }
        private val number = ByteArray(20)

        fun write(frame: DesktopIndexFrame) {
            ascii("{\"version\":1,\"mode\":")
            text(frame.mode)
            ascii(",\"epoch\":")
            text(frame.epoch)
            ascii(",\"revision\":")
            integer(frame.revision)
            ascii(",\"base\":")
            integer(frame.base)
            ascii(",\"entries\":")
            integer(frameEntries(frame).toLong())
            frame.error?.let {
                ascii(",\"error\":")
                text(it)
            }
            frame.settings?.let { settings ->
                ascii(",\"settings\":{")
                var first = true
                for ((key, value) in settings) {
                    if (!first) ascii(",")
                    first = false
                    text(key)
                    ascii(":")
                    when (value) {
                        null -> ascii("null")
                        is Boolean -> ascii(if (value) "true" else "false")
                        is Number -> integer(value.toLong())
                        else -> text(value.toString())
                    }
                }
                ascii("}")
            }
            ascii("}\n")
            val rows = frame.rows
            when (frame.mode) {
                "full" -> if (frame.snap != null) {
                    val snap = frame.snap
                    if (snap.delta == null) {
                        // 没有增量的一代：整份 base 都活着，直接写。
                        for (i in 0 until snap.rowCount) {
                            if (!IndexRows.isAlive(snap, i)) continue
                            row(snap, i)
                        }
                    } else {
                        // 带增量时先收集活行的 id，再跳过「父行不在这一帧里」的孤儿行：
                        // 桌面端会校验每一行都能从根走到，缺一个父行就整份拒绝导入。
                        // 有孤儿说明内存索引的不变式被破坏了，记一条日志（数量很小）。
                        val alive = HashSet<Long>(snap.rowCount * 2)
                        for (i in 0 until snap.rowCount) {
                            if (IndexRows.isAlive(snap, i)) alive.add(IndexRows.entryId(snap, i))
                        }
                        var orphans = 0
                        for (i in 0 until snap.rowCount) {
                            if (!IndexRows.isAlive(snap, i)) continue
                            val parent = IndexRows.parentEntryId(snap, i)
                            if (parent != 0L && parent !in alive) {
                                orphans++
                                continue
                            }
                            row(snap, i)
                        }
                        if (orphans > 0) {
                            android.util.Log.w("ViewFile/Desktop",
                                "desktop frame skipped $orphans orphan rows (parent not alive)")
                        }
                    }
                } else if (rows != null) for (i in 0 until rows.n) row(rows, i)
                "delta" -> for (change in checkNotNull(frame.changes)) {
                    output.write('['.code)
                    integer(change.id)
                    change.row?.let { row ->
                        output.write(','.code)
                        integer(row.parentId)
                        output.write(','.code)
                        text(row.name)
                        metadata(row.isDirectory, row.size, row.mtimeMs)
                    }
                    ascii("]\n")
                }
            }
            ascii("{\"done\":true}\n")
        }

        private fun row(rows: SearchIndex.SoA, i: Int) {
            output.write('['.code)
            integer(rows.entryId[i])
            output.write(','.code)
            integer(desktopParentId(rows, i))
            output.write(','.code)
            val ref = rows.nameRef[i]
            quoted(rows.namePool, rows.nameOff[ref], rows.nameOff[ref + 1])
            metadata(rows.isDir[i].toInt() == 1, rows.size[i], rows.mtime[i])
            ascii("]\n")
        }

        /** 带增量时的行：按虚拟下标读穿透，墓碑行由调用方跳过。 */
        private fun row(snap: SearchIndex.Snapshot, i: Int) {
            output.write('['.code)
            integer(IndexRows.entryId(snap, i))
            output.write(','.code)
            integer(IndexRows.parentEntryId(snap, i))
            output.write(','.code)
            quoted(IndexRows.namePool(snap, i), IndexRows.nameStart(snap, i), IndexRows.nameEnd(snap, i))
            metadata(IndexRows.isDir(snap, i), IndexRows.size(snap, i), IndexRows.mtime(snap, i))
            ascii("]\n")
        }

        private fun metadata(isDirectory: Boolean, size: Long, mtime: Long) {
            ascii(if (isDirectory) ",true," else ",false,")
            integer(size)
            output.write(','.code)
            integer(mtime)
        }

        private fun integer(value: Long) {
            // Keep the intermediate negative so Long.MIN_VALUE needs no special case.
            var n = if (value > 0) -value else value
            var start = number.size
            do {
                number[--start] = ('0'.code - (n % 10).toInt()).toByte()
                n /= 10
            } while (n != 0L)
            if (value < 0) number[--start] = '-'.code.toByte()
            output.write(number, start, number.size - start)
        }

        private fun ascii(value: String) {
            for (char in value) output.write(char.code)
        }

        private fun text(value: String) {
            val bytes = value.toByteArray(Charsets.UTF_8)
            quoted(bytes, 0, bytes.size)
        }

        private fun quoted(bytes: ByteArray, from: Int, to: Int) {
            output.write('"'.code)
            var start = from
            for (i in from until to) {
                val byte = bytes[i].toInt() and 0xff
                if (byte >= 32 && byte != '"'.code && byte != '\\'.code) continue
                output.write(bytes, start, i - start)
                output.write('\\'.code)
                if (byte == '"'.code || byte == '\\'.code) output.write(byte) else {
                    ascii("u00")
                    output.write(HEX[byte shr 4].code)
                    output.write(HEX[byte and 15].code)
                }
                start = i + 1
            }
            output.write(bytes, start, to - start)
            output.write('"'.code)
        }
    }

    private const val HEX = "0123456789abcdef"
}
