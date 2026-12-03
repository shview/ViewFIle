package com.viewfile.viewfile.core

import java.nio.ByteBuffer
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
    private val paths = ArrayList<String>(256)
    private var expected = 0
    private var metadataRead = 0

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
                val path = decodeUtf8()
                if (path.isEmpty() || '\u0000' in path) error("malformed root path")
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
                onRecord(RootBinaryRecord(paths[metadataRead], type, size, mtime * 1000))
                metadataRead++
                if (metadataRead == expected) {
                    paths.clear()
                    state = State.HEADER
                }
            }
        }
    }

    private fun decodeUtf8(): String = utf8.decode(ByteBuffer.wrap(field, 0, fieldSize)).toString()

    companion object {
        const val MAX_BATCH = 256
        private const val MAX_FIELD_BYTES = 1024 * 1024
    }
}

internal data class RootBinaryRecord(
    val rawPath: String,
    val type: String,
    val size: Long,
    val mtimeMs: Long,
)
