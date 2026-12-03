package com.viewfile.viewfile.core

/** Dense offsets keep search arrays proportional to row count even after many deletions. */
internal fun findDenseEntry(ids: LongArray, count: Int, id: Long): Int {
    if (id > 0L && id <= count.toLong() && ids[id.toInt() - 1] == id) return id.toInt() - 1
    return java.util.Arrays.binarySearch(ids, 0, count, id)
}

/** Build subtree intervals without allocating an array per entry or recursing with path depth. */
internal fun assignDirectoryIntervals(parent: IntArray, tin: IntArray, tout: IntArray) {
    val offsets = IntArray(parent.size + 1)
    for (p in parent) {
        if (p >= 0) offsets[p + 1]++
    }
    for (i in 1 until offsets.size) offsets[i] += offsets[i - 1]
    val children = IntArray(offsets.last())
    val cursors = offsets.copyOf(parent.size)
    for (child in parent.indices) {
        val p = parent[child]
        if (p >= 0) children[cursors[p]++] = child
    }

    var stack = IntArray(64)
    var timer = 0
    for (root in parent.indices) {
        if (parent[root] >= 0) continue
        var depth = 1
        stack[0] = root
        tin[root] = timer++
        while (depth > 0) {
            val item = stack[depth - 1]
            if (cursors[item] > offsets[item]) {
                val child = children[--cursors[item]]
                if (depth == stack.size) stack = stack.copyOf(stack.size * 2)
                stack[depth++] = child
                tin[child] = timer++
            } else {
                tout[item] = timer
                depth--
            }
        }
    }
    check(timer == parent.size) { "Index contains a detached directory cycle" }
}
