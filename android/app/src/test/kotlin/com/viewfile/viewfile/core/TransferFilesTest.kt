package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeNoException
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.IOException
import java.nio.file.Files

class TransferFilesTest {
    @get:Rule
    val folder = TemporaryFolder()

    @Test
    fun rejectsSourceAndItsDescendantsButAllowsSamePrefixSibling() {
        val source = folder.newFolder("source")
        val child = source.resolve("child")

        assertTrue(TransferFiles.overlapsSource(source, source))
        assertTrue(TransferFiles.overlapsSource(source, source.resolve("nested/../child")))
        assertFalse(TransferFiles.overlapsSource(source, folder.root.resolve("source-other")))
        assertEquals(TransferFiles.CopyResult.FAILED, TransferFiles.copyWithoutOverwrite(source, child))
        assertFalse(child.exists())
    }

    @Test
    fun rejectsDestinationAliasedIntoTheSourceTree() {
        val source = folder.newFolder("source")
        val alias = folder.root.resolve("alias")
        try {
            Files.createSymbolicLink(alias.toPath(), source.toPath())
        } catch (error: IOException) {
            assumeNoException(error)
        } catch (error: UnsupportedOperationException) {
            assumeNoException(error)
        }

        assertTrue(TransferFiles.overlapsSource(source, alias.resolve("child")))
        assertEquals(
            TransferFiles.CopyResult.FAILED,
            TransferFiles.copyWithoutOverwrite(source, alias.resolve("child")),
        )
        assertFalse(source.resolve("child").exists())
    }

    @Test
    fun crossFilesystemFallbackRemovesOnlyAfterACompleteCopy() {
        val source = folder.newFolder("source")
        source.resolve("content.txt").writeText("original")
        val target = folder.newFolder("target")
        target.resolve("keep.txt").writeText("keep")

        assertEquals(
            TransferFiles.CopyResult.FAILED,
            TransferFiles.copyWithoutOverwrite(source, target, removeSource = true),
        )
        assertEquals("original", source.resolve("content.txt").readText())
        assertEquals("keep", target.resolve("keep.txt").readText())

        val available = folder.root.resolve("available")
        assertEquals(
            TransferFiles.CopyResult.SUCCESS,
            TransferFiles.copyWithoutOverwrite(source, available, removeSource = true),
        )
        assertFalse(source.exists())
        assertEquals("original", available.resolve("content.txt").readText())
    }

    @Test
    fun copiesNestedFilesAndKeepsExistingTargetsIntact() {
        val source = folder.newFolder("source")
        source.resolve("nested").mkdir()
        source.resolve("nested/content.txt").writeText("original")
        val target = folder.root.resolve("copy")

        assertEquals(TransferFiles.CopyResult.SUCCESS, TransferFiles.copyWithoutOverwrite(source, target))
        assertEquals("original", target.resolve("nested/content.txt").readText())

        target.resolve("nested/content.txt").writeText("keep")
        assertEquals(TransferFiles.CopyResult.FAILED, TransferFiles.copyWithoutOverwrite(source, target))
        assertEquals("keep", target.resolve("nested/content.txt").readText())
        assertEquals("original", source.resolve("nested/content.txt").readText())
    }
}
