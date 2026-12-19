package com.viewfile.viewfile.core

import java.util.ArrayDeque
import java.util.concurrent.ConcurrentHashMap

internal data class DesktopIndexRow(
    val parentId: Long,
    val name: String,
    val isDirectory: Boolean,
    val size: Long,
    val mtimeMs: Long,
)

internal data class DesktopRowChange(val id: Long, val row: DesktopIndexRow?)

/** The desktop revision can advance with a DB transaction before the Android search SoA refreshes. */
internal class DesktopIndexFeed(
    private val nextRevision: () -> Long,
    private val maxRevisions: Int = 24,
    private val maxChanges: Int = DESKTOP_CHANGE_LIMIT,
) {
    private data class Commit(val base: Long, val revision: Long, val changes: List<DesktopRowChange>)
    private data class Baseline(
        val revision: Long,
        val snap: SearchIndex.Snapshot?,
        val usableScope: Boolean,
        val hasScanConfig: Boolean,
    )

    private val history = ArrayDeque<Commit>()
    private var historySize = 0
    private var baseline: Baseline? = null
    private var epoch = ""
    private var currentRevision = 0L
    private var entries = 0
    private var needsRebase = true

    fun publish(
        generationEpoch: String,
        rows: SearchIndex.SoA?,
        usableScope: Boolean,
        hasScanConfig: Boolean,
        captureAvailable: Boolean,
    ) = publish(
        generationEpoch,
        rows?.let { SearchIndex.Snapshot(it, ConcurrentHashMap(), emptyMap(), emptyMap()) },
        usableScope, hasScanConfig, captureAvailable,
    )

    fun publish(
        generationEpoch: String,
        snapshot: SearchIndex.Snapshot?,
        usableScope: Boolean,
        hasScanConfig: Boolean,
        captureAvailable: Boolean,
    ) {
        val count = snapshot?.liveCount ?: 0
        if (epoch != generationEpoch || needsRebase || !captureAvailable || count != entries) {
            clearHistory()
            currentRevision = nextRevision()
        }
        epoch = generationEpoch
        entries = count
        baseline = Baseline(currentRevision, snapshot, usableScope, hasScanConfig)
        needsRebase = false
    }

    /** A gap must force a coherent full reload before serving deltas again. */
    fun invalidate() {
        clearHistory()
        needsRebase = true
    }

    fun committed(changes: List<DesktopRowChange>, countDelta: Int): Long? {
        if (baseline == null || needsRebase || changes.isEmpty()) return null
        if (changes.size > maxChanges || entries + countDelta < 0) {
            invalidate()
            return null
        }
        val previous = currentRevision
        currentRevision = nextRevision()
        entries += countDelta
        history.addLast(Commit(previous, currentRevision, changes))
        historySize += changes.size
        while (history.size > maxRevisions || historySize > maxChanges) {
            historySize -= history.removeFirst().changes.size
        }
        return currentRevision
    }

    fun frame(requestEpoch: String?, requestRevision: Long?): DesktopIndexFrame {
        val published = baseline ?: return DesktopIndexFrame("waiting", "", 0)
        if (!published.usableScope) {
            return DesktopIndexFrame("error", epoch, currentRevision, error = "Index scope requires rebuilding")
        }
        val fullCount = published.snap?.liveCount ?: 0
        if (fullCount == 0 && !published.hasScanConfig) {
            return DesktopIndexFrame("waiting", epoch, currentRevision)
        }
        val sameEpoch = requestEpoch == epoch && requestRevision != null
        if (sameEpoch && !needsRebase) {
            if (requestRevision == currentRevision) {
                return DesktopIndexFrame("same", epoch, currentRevision, currentRevision, entries)
            }
            if (requestRevision!! in 1 until currentRevision) {
                val changes = changesSince(requestRevision)
                if (changes != null) {
                    return DesktopIndexFrame("delta", epoch, currentRevision, requestRevision, entries, changes = changes)
                }
            }
        }
        // Never replace a desktop index with a full snapshot behind its applied revision.
        if (sameEpoch && requestRevision!! >= published.revision) {
            return DesktopIndexFrame("waiting", epoch, currentRevision)
        }
        return DesktopIndexFrame("full", epoch, published.revision, entries = fullCount,
            rows = published.snap?.soa, snap = published.snap)
    }

    fun hasCurrentCommitBaseline(): Boolean = baseline != null && !needsRebase

    fun shouldRefreshBaseline(frame: DesktopIndexFrame): Boolean =
        needsRebase || (frame.mode == "full" && frame.revision < currentRevision) ||
            (frame.mode == "waiting" && baseline?.revision != currentRevision)

    private fun changesSince(revision: Long): List<DesktopRowChange>? {
        val commits = history.dropWhile { it.base < revision }
        if (commits.firstOrNull()?.base != revision || commits.lastOrNull()?.revision != currentRevision) return null
        if (commits.size == 1) return commits.single().changes
        val latest = HashMap<Long, DesktopRowChange>()
        for (commit in commits) for (change in commit.changes) latest[change.id] = change
        return latest.values.sortedBy { it.id }
    }

    private fun clearHistory() {
        history.clear()
        historySize = 0
    }
}
