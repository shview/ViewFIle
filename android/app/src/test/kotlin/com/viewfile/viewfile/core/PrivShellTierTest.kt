package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 特权后端的选择顺序：root > Shizuku > ADB 授权通道（桌面端 adb 拉起的 shell 守护进程）。
 * ADB 授权通道是「没有 root、也没装 Shizuku」的手机上的第四条路，权限与 Shizuku 的 shell
 * 模式相同；不可用时必须原样退回 NONE，不能把原来能用的 root/Shizuku 挤掉。
 */
class PrivShellTierTest {
    private fun pick(root: Boolean, shizuku: Boolean, adb: Boolean) =
        PrivShell.pickTier(root, shizuku, adb)

    @Test
    fun rootWinsOverEveryOtherBackend() {
        assertEquals(PrivShell.Tier.ROOT, pick(true, true, true))
        assertEquals(PrivShell.Tier.ROOT, pick(true, false, true))
    }

    @Test
    fun shizukuIsNextWhenThereIsNoRoot() {
        assertEquals(PrivShell.Tier.SHIZUKU, pick(false, true, true))
        assertEquals(PrivShell.Tier.SHIZUKU, pick(false, true, false))
    }

    @Test
    fun adbShellIsUsedWhenNeitherRootNorShizukuIsAvailable() {
        assertEquals(PrivShell.Tier.ADB_SHELL, pick(false, false, true))
    }

    @Test
    fun withoutAnyBackendTheTierStaysNone() {
        assertEquals(PrivShell.Tier.NONE, pick(false, false, false))
    }

    @Test
    fun theNewTierKeepsTheOldEnumValuesStable() {
        // 扫描配置里存的是 tier 的 name（见 Engine 的 scan_cfg），旧值不能改名字。
        assertEquals("ROOT", PrivShell.Tier.ROOT.name)
        assertEquals("SHIZUKU", PrivShell.Tier.SHIZUKU.name)
        assertEquals("NONE", PrivShell.Tier.NONE.name)
        assertEquals("ADB_SHELL", PrivShell.Tier.ADB_SHELL.name)
    }

    @Test
    fun shellIdentitiesCannotReadAppPrivateData() {
        // shell 身份（Shizuku / ADB 授权）能读共享存储视图与 tmp，但 /data/data 只有 root。
        assertEquals(true, PrivShell.needsRealRoot("/data/data"))
        assertEquals(true, PrivShell.needsRealRoot("/data/data/com.tencent.mm/files"))
        assertEquals(false, PrivShell.needsRealRoot("/data/media/0"))
        assertEquals(false, PrivShell.needsRealRoot("/data/media/0/Android/data"))
        assertEquals(false, PrivShell.needsRealRoot("/data/local/tmp"))
    }
}
