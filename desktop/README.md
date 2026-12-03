# ViewFile for Windows

Flutter 桌面端通过 ADB 导入 Android 端已发布的文件索引，再同步后续变更。索引范围与排除规则在 Android 端设置。

路径导航、固定目录、快捷操作和 CSV 导出的使用方法见[新增功能使用指南](../docs/USER_GUIDE.md)。

## 连接手机

1. 安装支持桌面同步的 Android 版 ViewFile，并在手机上建立索引。
2. 开启 USB 调试，连接 Windows 并在手机上授权。电脑安装 [Android Platform Tools](https://developer.android.com/tools/releases/platform-tools)。
3. 解压 Windows 包并运行 `ViewFile.exe`。首次连接会打开手机上的 ViewFile。多台设备连接时，在桌面端选择对应设备。

Windows 通过 ADB 本地转发访问授权会话。首次连接时导入完整索引，后续等待 Android 数据库提交并接收增量。Android 应用退到后台期间仍可同步，系统结束 Android 进程后由桌面端尝试恢复连接。文件读写按手机权限执行。

插入一台已授权的手机后，程序会自动选择它。当前设备断开后，如果只剩一台已授权设备，桌面端会自动切换。多台设备同时可用时，可以从左下角「设备连接」选择。

## 搜索和外观

- 在「文件搜索」输入关键词。搜索在后台执行，结果分页显示，连续输入会优先处理当前查询。可从左侧固定目录直接打开常用位置，点击顶部侧栏按钮为结果留出更多空间。
- 「筛选」支持文件类型、大小、日期、隐藏项和大小写等条件。搜索框也支持 `>10mb today`、`ext:pdf`、`"项目 报告"` 和 `AND`、`OR`、`NOT`。
- Windows 界面以 Material 组件为基础，使用紧凑侧栏、细分隔线和可收起的文件详情。左下角的「外观」支持浅色、深色和跟随系统，偏好保存在本机。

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

分发 `build\windows\x64\runner\Release` 整个文件夹。Windows 运行时需要 Microsoft Visual C++ Redistributable。
