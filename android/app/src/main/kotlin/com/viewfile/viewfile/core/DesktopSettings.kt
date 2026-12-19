package com.viewfile.viewfile.core

/**
 * 桌面端设置页要显示的「手机侧状态」。
 *
 * 抽成纯函数是为了能在 JVM 单测里钉住契约：拿不到的值一律是 `null`（界面显示「未知」），
 * 不补 0、不猜；紧凑数据库按索引库的页大小推（8 KB 页 = 打开）。
 */
internal fun desktopSettingsOf(
    deep: Boolean?,
    system: Boolean?,
    pageSize: Long?,
    root: Boolean?,
    storage: Boolean?,
    watchMode: String?,
    entries: Int?,
): Map<String, Any?> = mapOf(
    "deep" to deep,
    "system" to system,
    "compact" to pageSize?.let { it == 8192L },
    "root" to root,
    "storage" to storage,
    "watch" to watchMode,
    "entries" to entries,
)
