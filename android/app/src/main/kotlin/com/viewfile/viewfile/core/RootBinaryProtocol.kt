package com.viewfile.viewfile.core

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

internal class RootBinaryRecordParser(
    private val onRecord: (RootBinaryRecord) -> Unit,
) {
    private enum class State { HEADER, PATHS, META }
    private var state = State.HEADER
    private var field = ByteArray(256)
    private var fieldSize = 0
    private val utf8 = Charsets.UTF_8.newDecoder()
        .onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
    // null 表示这个路径不是合法 UTF-8，对应的记录跳过。
    private val paths = ArrayList<String?>(256)
    private var expected = 0
    private var metadataRead = 0
    private var skipped = 0
    private var vanished = 0

    /** 因为路径不是合法 UTF-8 而跳过的记录数。 */
    val skippedRecords: Int get() = skipped

    /** 列举过程中已经消失的条目数。 */
    val vanishedRecords: Int get() = vanished

    fun accept(bytes: ByteArray, length: Int = bytes.size) {
        require(length in 0..bytes.size)
        var cursor = 0
        while (cursor < length) {
            val delimiter: Byte = if (state == State.PATHS) 0 else '\n'.code.toByte()
            val start = cursor
            while (cursor < length && bytes[cursor] != delimiter) cursor++
            appendField(bytes, start, cursor)
            if (cursor < length) {
                consumeField()
                fieldSize = 0
                cursor++
            }
        }
    }

    fun finish() {
        if (state != State.HEADER || fieldSize != 0 || paths.isNotEmpty()) {
            error("truncated root binary record")
        }
    }

    private fun appendField(bytes: ByteArray, start: Int, end: Int) {
        val nextSize = fieldSize + (end - start)
        if (nextSize > MAX_FIELD_BYTES) error("root record field overflow")
        if (nextSize > field.size) {
            field = field.copyOf(maxOf(nextSize, field.size * 2).coerceAtMost(MAX_FIELD_BYTES))
        }
        bytes.copyInto(field, fieldSize, start, end)
        fieldSize = nextSize
    }

    private fun consumeField() {
        when (state) {
            State.HEADER -> {
                val header = decodeUtf8()
                if (!header.startsWith("B") || header.length < 2 ||
                    header.drop(1).any { !it.isDigit() }
                ) error("malformed root batch header")
                expected = header.drop(1).toIntOrNull()
                    ?.takeIf { it in 1..MAX_BATCH } ?: error("root batch count overflow")
                paths.clear()
                metadataRead = 0
                state = State.PATHS
            }
            State.PATHS -> {
                val path = decodePath()
                if (path != null && (path.isEmpty() || '\u0000' in path)) error("malformed root path")
                paths.add(path)
                if (paths.size == expected) state = State.META
            }
            State.META -> {
                val parts = decodeUtf8().split('|')
                if (parts.size != 3) error("malformed root metadata")
                val type = parts[0]
                if (type.isEmpty()) error("malformed root type")
                val size = parts[1].toLongOrNull() ?: error("malformed root size")
                val mtime = parts[2].toLongOrNull() ?: error("malformed root mtime")
                if (size < 0) error("negative root size")
                if (mtime !in Long.MIN_VALUE / 1000..Long.MAX_VALUE / 1000) error("root mtime overflow")
                val path = paths[metadataRead]
                when {
                    // 路径不是合法 UTF-8 的条目跳过。别的系统写入的文件名确实可能带这种字节，
                    // 为它让整次扫描失败，root 视图就永远建不出索引。协议本身的校验都在：
                    // 批次计数、元数据格式和截断检测出错时照样整体失败。
                    path == null -> skipped++
                    // 列举过程中条目消失了（下载、缓存目录里很常见）：不算失败，下一次同步自然一致。
                    type == GONE -> vanished++
                    else -> onRecord(RootBinaryRecord(path, type, size, mtime * 1000))
                }
                metadataRead++
                if (metadataRead == expected) {
                    paths.clear()
                    state = State.HEADER
                }
            }
        }
    }

    private fun decodeUtf8(): String = utf8.decode(ByteBuffer.wrap(field, 0, fieldSize)).toString()

    /** 解码失败返回 null：这个条目跳过，不影响后面的字段。 */
    private fun decodePath(): String? = try {
        decodeUtf8()
    } catch (_: CharacterCodingException) {
        utf8.reset()
        null
    }

    companion object {
        const val MAX_BATCH = 256

        /** 列举时条目已经不在时，stat 那一步给出的类型。不会和 stat 的 %F 输出重名。 */
        const val GONE = "gone"
        private const val MAX_FIELD_BYTES = 1024 * 1024
    }
}

internal data class RootBinaryRecord(
    val rawPath: String,
    val type: String,
    val size: Long,
    val mtimeMs: Long,
)
