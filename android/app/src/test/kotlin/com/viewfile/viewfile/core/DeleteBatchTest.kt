package com.viewfile.viewfile.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DeleteBatchTest {
    @Test
    fun `descendants of a directory removed earlier in the batch are already gone`() {
        val batch = DeleteBatch()
        assertFalse(batch.alreadyGone("/storage/emulated/0/Download/dir/a.txt"))
        batch.record("/storage/emulated/0/Download/dir", removed = true)
        assertTrue(batch.alreadyGone("/storage/emulated/0/Download/dir/a.txt"))
        assertTrue(batch.alreadyGone("/storage/emulated/0/Download/dir/sub/deep.txt"))
        assertFalse(batch.alreadyGone("/storage/emulated/0/Download/other/a.txt"))
    }

    @Test
    fun `a directory that could not be removed does not hide its descendants`() {
        val batch = DeleteBatch()
        batch.record("/storage/emulated/0/Download/dir", removed = false)
        assertFalse(batch.alreadyGone("/storage/emulated/0/Download/dir/a.txt"))
    }

    @Test
    fun `a shared name prefix is not a parent directory`() {
        val batch = DeleteBatch()
        batch.record("/storage/emulated/0/Download/dir", removed = true)
        assertFalse(batch.alreadyGone("/storage/emulated/0/Download/directory/a.txt"))
        assertFalse(batch.alreadyGone("/storage/emulated/0/Download/dir"))
    }
}
