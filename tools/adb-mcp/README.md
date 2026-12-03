# ViewFile ADB MCP

同一个 stdio MCP 服务提供 Android 调试采集和 ViewFile Desktop 的本机控制。

## 运行

需要 Node.js 20 或更高版本。使用 Android 调试工具还需要 Android Platform Tools 和已授权 USB 调试的设备。在仓库根目录安装依赖。

```sh
npm ci --prefix tools/adb-mcp
```

在支持 stdio MCP 的客户端中添加以下配置。将脚本路径改成你本机的仓库路径。

```json
{
  "mcpServers": {
    "viewfile-adb": {
      "command": "node",
      "args": ["E:/h1/android/viewfile/tools/adb-mcp/server.mjs"],
      "env": { "VIEWFILE_ADB": "C:/platform-tools/adb.exe" }
    }
  }
}
```

`adb` 已在客户端进程的 PATH 时，可以省略 `VIEWFILE_ADB`。单台就绪设备会自动选中。连接多台设备时，可传 `serial`，也可通过 `VIEWFILE_ADB_SERIAL` 或 `ANDROID_SERIAL` 设置默认值。

## 调试工具

| 工具 | 返回内容 |
| --- | --- |
| `viewfile_list_devices` | ADB 设备、连接状态和识别到的型号 |
| `viewfile_status` | Android 版本、APK 安装信息、PID、前台状态、所有文件访问权限、近期进程退出原因 |
| `viewfile_logs` | 指定 ViewFile 标签的近期日志。可传 `since` 和 `followSeconds` 做短时采样 |
| `viewfile_java_crashes` | ViewFile 的近期 AndroidRuntime Java 崩溃栈 |
| `viewfile_storage_stat` | 指定共享存储路径的存在性、类型、大小和 mtime。目录大小为 `stat` 元数据 |

复现新增同步时，先用 `viewfile_status` 确认进程在前台，再用 `viewfile_logs` 设置 `{"tags":["Watch","Sync","Scan","Search"],"followSeconds":20}` 采样。在采样期间创建测试文件，并用 `viewfile_storage_stat` 确认磁盘状态。日志可用于对照监听状态、增量对账、内存索引发布和搜索命中数。日志可能包含搜索词与路径。

这些 Android 调试工具读取设备状态、应用日志和共享存储路径元数据，使用已授权的 ADB shell 身份。

## 控制 Windows 桌面应用

此功能需要 Node.js 20+ 和支持控制桥的 ViewFile Desktop。在 ViewFile.exe 所在目录启动桌面应用。

```powershell
.\ViewFile.exe --mcp
```

桌面应用启动后，沿用上面的 stdio MCP 配置。客户端从 %LOCALAPPDATA%\ViewFile Desktop\DesktopControl.json 读取当前桥接状态。使用自定义位置时，在 MCP 服务的 env 中设置 VIEWFILE_DESKTOP_STATE 为完整文件路径。控制请求由本机回环地址接收，应用退出后控制会话结束。

| 工具 | 参数与用途 |
| --- | --- |
| viewfile_desktop_status | 读取当前工作区、索引来源和状态 |
| viewfile_desktop_detect_devices | 刷新桌面应用的设备列表 |
| viewfile_desktop_select_device | serial 为桌面应用识别到的设备序列号 |
| viewfile_desktop_switch_workspace | workspace 为 files、space 或 snapshots |
| viewfile_desktop_open_path | path 为当前索引中的 Android 绝对路径，如 /storage/emulated/0/Download |
| viewfile_desktop_search | query 为搜索条件，limit 可选，范围 1–50，默认 20 |

桌面工具将应用返回的数据放在 result 字段。先调用 viewfile_desktop_status 检查连接，再切换工作区、打开目录或搜索。控制动作可以改变窗口中的工作区、连接或搜索状态。

在仓库根目录可以用以下命令验证 MCP 注册、本地请求、超时和令牌脱敏。测试使用模拟桥接服务。

```sh
node --test tools/adb-mcp/desktop-control.test.mjs
```
