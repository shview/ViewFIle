package com.viewfile.viewfile.core

internal object BatchRename {
    enum class PathState { EXISTS, MISSING, UNREADABLE }

    data class Item(val path: String, val newName: String)

    data class Row(val item: Item, val target: String?, val error: String? = null) {
        val changed get() = target != null && target != item.path

        fun toMap(applied: Boolean = false) = mapOf(
            "path" to item.path, "target" to target, "changed" to changed, "error" to error,
            "applied" to applied,
        )
    }

    fun validName(name: String): Boolean =
        name.isNotEmpty() && name != "." && name != ".." &&
            '/' !in name && '\u0000' !in name && name.toByteArray(Charsets.UTF_8).size <= 255

    fun prepare(
        items: List<Item>,
        readStates: (Set<String>) -> Map<String, PathState>,
    ): List<Row> {
        val rows = items.map { item ->
            val parent = item.path.substringBeforeLast('/')
            val name = item.newName
            when {
                !item.path.startsWith('/') ||
                    item.path.contains("!/") ||
                    item.path.toByteArray(Charsets.UTF_8).size > 4095 ||
                    item.path.drop(1).split('/').any {
                        it.isEmpty() || it == "." || it == ".." || '\u0000' in it
                    } -> Row(item, null, "源路径不支持批量重命名")
                !validName(name) -> Row(item, null, "名称不合法或超过 255 字节")
                else -> Row(item, "$parent/$name")
            }
        }
        val sourceCounts = rows.groupingBy { it.item.path }.eachCount()
        val targets = rows.filter { it.changed }.groupingBy { it.target }.eachCount()
        val changedSources = rows.filter { it.changed }.mapTo(HashSet()) { it.item.path }
        val nested = HashSet<String>()
        for (row in rows.filter { it.target != null }) {
            var parent = row.item.path.substringBeforeLast('/')
            while (parent.isNotEmpty()) {
                if (parent in changedSources) {
                    nested.add(parent)
                    nested.add(row.item.path)
                }
                parent = parent.substringBeforeLast('/', "")
            }
        }
        val checked = rows.map { row ->
            val message = when {
                row.error != null -> row.error
                sourceCounts.getValue(row.item.path) > 1 -> "重复选择了同一路径"
                row.item.path in nested -> "父目录和子项目不能同时重命名"
                row.changed && (targets[row.target] ?: 0) > 1 -> "批次内出现重复目标名称"
                row.changed && row.target in sourceCounts -> "目标路径是批次中的其他源项目"
                else -> null
            }
            row.copy(error = message)
        }
        val paths = buildSet {
            for (row in checked) if (row.error == null) {
                add(row.item.path)
                if (row.changed) add(checkNotNull(row.target))
            }
        }
        val states = readStates(paths)
        return checked.map { row ->
            val error = row.error ?: when {
                states[row.item.path] == PathState.MISSING -> "源项目已不存在"
                states[row.item.path] != PathState.EXISTS -> "无法读取源项目"
                !row.changed -> null
                states[row.target] == PathState.EXISTS -> "已存在同名项目"
                states[row.target] != PathState.MISSING -> "无法检查目标路径"
                else -> null
            }
            row.copy(error = error)
        }
    }

    fun apply(
        rows: List<Row>,
        rename: (String, String) -> String?,
    ): Map<String, Any?> {
        if (rows.any { it.error != null }) {
            return mapOf(
                "ok" to false, "succeeded" to 0,
                "error" to "预检发现冲突，尚未执行重命名",
                "rows" to rows.map { it.toMap() },
            )
        }
        var succeeded = 0
        val results = rows.map { row ->
            if (!row.changed) return@map row
            val name = checkNotNull(row.target).substringAfterLast('/')
            val error = try {
                rename(row.item.path, name)
            } catch (e: Exception) {
                "无法确认重命名结果（请刷新后检查）"
            }
            if (error == null) succeeded++
            row.copy(error = error)
        }
        return mapOf(
            "ok" to results.none { it.error != null }, "succeeded" to succeeded,
            "attempted" to rows.any { it.changed },
            "rows" to results.map { it.toMap(applied = it.changed && it.error == null) },
        )
    }
}
