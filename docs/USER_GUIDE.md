# ViewFile 新功能使用指南

适用于 Windows 1.5.5 和 Android 1.1.5。Windows 解压后运行 `ViewFile.exe`。电脑上已有 adb 时直接用它，没有时用发布包自带的 `adb\`，都不必另外安装 Platform Tools；要指定别的 adb，设 `VIEWFILE_ADB` 环境变量指向它的完整路径。连接手机前，在手机上完成 ViewFile 的文件权限授权与索引，再通过 USB 连接并在手机上授权调试。自带的 adb 只是官方 Platform Tools 的一份拷贝，来源见 [Android Platform Tools](https://developer.android.com/tools/releases/platform-tools)。

## Windows 文件搜索

| 操作 | 作用 | 用法 |
| --- | --- | --- |
| 目录树浏览 | 不输入关键词时逐层查看目录 | 点文件夹前的箭头展开，或选中后按 `→` 展开、`←` 折叠。文件夹一行显示递归大小，右侧短条是它占父目录的比例。单击选中，再点一次进入文件夹。 |
| 路径直达 | 快速打开已知目录，便于从日志或聊天记录复制路径 | 按 `Ctrl+L` 或 `Alt+D`，输入 Android 绝对路径，例如 `/storage/emulated/0/Download`，然后按 `Enter`。 |
| 目录历史 | 在刚浏览过的目录之间来回切换 | 点击路径栏旁的前进、后退按钮，或按 `Alt+←`、`Alt+→`。按 `Alt+↑` 返回上一级。 |
| 固定目录 | 随时回到高频目录 | 打开目录，在「固定目录」菜单选择「固定当前目录」。此后从左侧固定目录或该菜单进入。再次选择「取消固定当前目录」可移除。 |
| 详情窗格 | 查看所选条目的完整信息 | 点击工具栏的「详情窗格」按钮，打开或收起右侧面板。 |
| 结果菜单 | 从命中的文件快速进入下一步 | 右键结果，或选中后按 `Shift+F10`。可打开所在目录、复制路径、分析空间或缩小搜索范围。`Ctrl+Enter` 打开所在目录，`Ctrl+Shift+C` 复制路径。 |
| 窗口标题条 | 拖动窗口、最大化与还原、关闭都在标题条上 | 顶部标题条中间空白处按住拖动（双击最大化/还原），右侧三个按钮分别是最小化、最大化/还原、关闭；窗口四边四角可拖动改变大小。 |
| 快捷操作 | 用一个入口切换工作区或执行常用动作 | 按 `Ctrl+K`，也可点击左侧栏的「快捷操作」。输入“快照”“刷新”或“深色”等关键词，用 `↑`、`↓` 选择，按 `Enter` 执行。 |

路径导航使用当前手机索引或已打开的快照。固定目录按手机保存，同一台手机的快照可使用相同的固定项。目录历史用于当前 Windows 运行会话。

### 导出搜索结果

1. 输入关键词，按需要设置文件类型、大小、日期或目录范围。
2. 待结果更新后，点击右上角的「导出 CSV」，选择保存位置。
3. 导出使用当次搜索的条件与排序，包含所有匹配项。完成后会显示导出条数。

例如，在下载目录搜索 `ext:pdf >10mb`，可以导出大于 10 MB 的 PDF 清单。CSV 采用带 BOM 的 UTF-8，路径、大小与修改时间可用于筛查和记录。可能被表格软件识别为公式的名称会按文本写入。

### 导出快照差异

打开「快照对比」，选择两份索引进行比较。比较生成后点击「导出全部差异为 CSV」，保存变更类别、路径及比较前后的信息。可在整理目录前后各保存一份快照，完成后将差异作为操作记录。

## Android 搜索

- **搜索某个常用目录**　打开搜索页并点「搜索目录」。从「最近目录」选择最近用过的最多 12 个目录，从「收藏位置」使用已有收藏，也可通过「浏览目录」选择新的范围。
- **快速缩小结果**　点「最近 7 天」筛选近期修改的文件，点「≥100 MB」找大文件。两项可以组合，也可以在搜索框空白时使用。点击「清除筛选」会按原关键词和目录重新查询。
- **在结果附近继续找**　点击结果的「结果操作」，可以打开所在目录、在所在目录搜索，或复制完整路径。

例如，想找近期下载的大文件时，先打开「搜索目录」进入 `Download`，再同时启用「最近 7 天」和「≥100 MB」。

## 交互参考

侧栏、工作区和结果详情的第一版参考了 Alpha 和 WeChatDataAnalysis。Windows 1.4 的紧凑侧栏和统一页头参考 Linear，数据表的对齐和分隔参考 Vercel Geist；Windows 1.5 在此基础上统一了中性灰配色、Inter 与 Noto Sans SC 字体、发丝线分隔和目录树浏览。[Alpha](https://github.com/xunchahaha/alpha-releases) · [WeChatDataAnalysis](https://github.com/LifeArchiveProject/WeChatDataAnalysis) · [Linear 工作区](https://linear.app/changelog/2026-03-12-ui-refresh) · [Vercel Geist 表格](https://vercel.com/geist/table)

路径快捷键、固定目录、搜索结果操作、快捷面板和 CSV 导出参考了这些项目的公开说明。[Windows 资源管理器快捷键](https://support.microsoft.com/en-gb/accessibility/windows/keyboard-shortcuts-in-windows) · [Files 侧栏](https://files.community/docs/features/sidebar) · [Everything 快捷键](https://www.voidtools.com/support/everything/keyboard_shortcuts/) · [VS Code 命令面板](https://code.visualstudio.com/docs/editing/getting-started/userinterface#_command-palette) · [WizTree 使用指南](https://www.diskanalyzer.com/guide)
