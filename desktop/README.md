# ViewFile for Windows

Flutter 桌面端通过 ADB 导入 Android 端已发布的文件索引，再同步后续变更。索引范围与排除规则在 Android 端设置。

路径导航、固定目录、快捷操作和 CSV 导出的使用方法见[新增功能使用指南](../docs/USER_GUIDE.md)。

## 连接手机

1. 安装支持桌面同步的 Android 版 ViewFile，并在手机上建立索引。
2. 开启 USB 调试，连接 Windows 并在手机上授权。电脑上已经有 adb 就用它，没有的话用发布包自带的 `adb\`（`adb.exe` 与两个 `AdbWin*.dll`），不必另外安装 Platform Tools。查找顺序：`VIEWFILE_ADB` 环境变量 → 系统 `PATH` → `ANDROID_HOME` / `ANDROID_SDK_ROOT` / `%LOCALAPPDATA%\Android\Sdk` → 发布包内的 `adb\`（或 `adb\platform-tools\`）。自带的那份放最后，是因为不同版本的 adb 客户端会互相重启 server，装上 ViewFile 不该影响你已有的工程。
3. 解压 Windows 包并运行 `ViewFile.exe`。首次连接会打开手机上的 ViewFile。多台设备连接时，在桌面端选择对应设备。

Windows 通过 ADB 本地转发访问授权会话。首次连接时导入完整索引，后续等待 Android 数据库提交并接收增量。Android 应用退到后台期间仍可同步，系统结束 Android 进程后由桌面端尝试恢复连接。文件读写按手机权限执行。

插入一台已授权的手机后，程序会自动选择它。当前设备断开后，如果只剩一台已授权设备，桌面端会自动切换。多台设备同时可用时，可以从左下角「设备连接」选择。

## 浏览、搜索和外观

- 窗口没有系统标题栏：顶部 40 像素高的标题条是界面的一部分，左侧与侧栏同色一路顶到窗口上沿，中间空白处按住可以拖动窗口（双击即最大化/还原，贴边拖动可用 Aero Snap），右侧是最小化、最大化/还原、关闭三个按钮。窗口四边与四角可以拖动改变大小。
- 左侧栏切换「文件搜索」「空间分析」「快照对比」，下方是固定目录和设备连接；窗口较窄时收成图标栏。`Ctrl+K` 打开快捷操作，可直接跳到工作区或切换外观。
- 不输入关键词时，当前目录以可展开的目录树显示：点文件夹前的箭头，或按 `→` 展开、`←` 折叠。文件夹显示递归大小，右侧短条是它占父目录的比例。单击选中，再点一次进入文件夹。
- 输入关键词即在当前目录（或整个索引）中搜索。搜索在后台执行，结果带路径列，分页显示，连续输入会优先处理当前查询。多选后可在浮动条中复制路径、下载、重命名或删除。
- 「筛选」支持文件类型、大小、日期、隐藏项和大小写等条件。搜索框也支持 `>10mb today`、`ext:pdf`、`"项目 报告"` 和 `AND`、`OR`、`NOT`。
- 工具栏的「详情窗格」打开右侧的文件详情。左下角的「外观」支持浅色、深色和跟随系统，标题栏随主题变色，偏好保存在本机。
- 传输或导出进行中关闭窗口会先确认，以免在手机或电脑上留下未完成的临时文件。

## 字体

界面文字使用随包内置的 Inter 4.001 和 Noto Sans SC 2.04（子集），不依赖系统字体。两者均以 SIL Open Font License 1.1 授权，许可全文在发布包的 `licenses` 目录，源码中位于 `desktop/assets/fonts`。

## 目录与快照

- 目录树显示直接大小、递归大小、父目录大小和占父目录比例。矩形面积按文件逻辑大小计算，点击目录可下钻。
- 快照记录路径、类型、大小和修改时间，可离线打开。比较同一手机的快照可查看新增、移除和属性变化。
- 快照与搜索收藏默认保存在 `%LOCALAPPDATA%\ViewFile Desktop`。

## 通过 MCP 控制桌面端

运行 `ViewFile.exe --mcp` 显式开启本机控制，再在支持 stdio 的 MCP 客户端添加 ViewFile。可读取连接状态、检测或选择设备、切换工作区、打开路径和运行搜索。安装依赖与客户端配置见 [ViewFile MCP 使用说明](../tools/adb-mcp/README.md)。

## 构建

开发环境使用 Flutter SDK 和 Visual Studio 的「使用 C++ 的桌面开发」工作负载。

~~~powershell
cd desktop
flutter pub get
flutter build windows --release
~~~

分发 `build\windows\x64\runner\Release` 整个文件夹。分发时一并附上 `assets\fonts` 里的两份字体许可文件。Windows 运行时需要 Microsoft Visual C++ Redistributable。
