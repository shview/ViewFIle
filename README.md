# ViewFile

**Android 上的 Everything + 桌面端的 WizTree/快照工具，通过 USB 把两端的索引用同一份。**

手机端负责建立全盘索引并在前台保持它最新；桌面端（Windows）连上手机后镜像这份索引，于是你可以在电脑上**毫秒级搜索整台手机的 44 万条文件**、查看目录树与空间占用、拍快照并比较两次快照的差异，还能通过 MCP 把这些能力交给 AI 客户端。

- 手机端：Flutter UI + Kotlin 原生引擎，免 Root / Shizuku / Root 三层特权，不联网、无后台常驻。
- 桌面端：Flutter（Windows），ADB 传输，自带 adb，无需另装 Platform Tools。
- 两端通信：手机端发布索引 → 桌面端镜像（首次整份、之后增量），文件操作走 ADB。

> 当前版本：**Windows 1.5.7 / Android 1.1.9**。Android 包目前是 debug 签名（与历史版本一致，可直接覆盖安装），对外分发前需要换成正式签名。

---

## 界面

### 桌面端

**目录树浏览（不输入关键词时）**：文件夹一行显示递归大小与占父目录比例，点箭头或按 `→` 展开。

![目录树（浅色）](docs/images/desktop-browse-tree-light.png)

**深色主题**：三套工作区、筛选面板、详情窗格全部有深色主题，标题栏随主题变色。

![目录树（深色）](docs/images/desktop-browse-tree-dark.png)

**搜索与筛选**：结果带路径列、分页加载；「筛选」支持类型、大小、日期、隐藏项、大小写；搜索框还支持 `>10mb today`、`ext:pdf`、`"项目 报告"`、`AND / OR / NOT`。

![筛选面板](docs/images/desktop-filters-light.png)

**空间分析**：左侧可展开的目录树表格（递归大小 / 直接大小 / 父目录占比），右侧汇总数字与图块。

![空间分析](docs/images/desktop-space-light.png)

**快照对比**：并排选基准与对比，带计数的变更筛选，32 px 的变更行。

![快照对比](docs/images/desktop-snapshots-light.png)

**自绘标题栏**：去掉系统标题栏，侧栏颜色顶到窗口上沿；顶部条左侧是应用标记、右侧是最小化 / 最大化-还原 / 关闭，中间可拖动（双击最大化、贴边可 Snap、四边四角可缩放）。

![真实窗口（浅色）](docs/images/desktop-real-real-files-light.png)

![真实窗口（深色）](docs/images/desktop-real-real-files-dark.png)

**窄窗口**：窗口变窄时侧栏收成纯图标栏。

![窄窗口](docs/images/desktop-narrow-light.png)

**快捷操作**：`Ctrl+K` 打开命令面板，可直接跳到工作区、切换外观、刷新设备。

![快捷操作](docs/images/desktop-quick-actions-light.png)

### 手机端

![手机端侧栏](docs/images/phone-drawer.png)

![手机端 root 视图](docs/images/phone-root-view.png)

---

## 功能

### 手机端（Android）

- **即时搜索**：内存 SoA 索引；输入即出结果，总数即时返回、内容按页拉取。
- **搜索语法与筛选**：大小 `>10mb`、`1mb..50mb`，时间 `today`、`>2024-01-01`，类型分类，隐藏项，大小写。
- **三层特权访问**：T1 免 Root（所有文件访问权限）／T2 Shizuku（`Android/data`、`Android/obb`）／T3 Root（`/data/data` 深度索引、系统分区）。
- **文件管理**：浏览、复制、移动、删除、重命名、分享、多选、MD5/SHA1/SHA256 校验；删除默认进回收站。
- **内置查看器**：图片（缩放/滑动/缩略图）、视频/音频（ExoPlayer）、文本（等宽渲染 + 文内搜索高亮跳转）。
- **压缩包浏览**：zip（纯 Dart）与 rar（自带 unrar）可直接进入虚拟层级，内部文件可打开/校验/提取。
- **空间分析**：WizTree 式树形展开 + 下钻饼图，支持多选批量清理。
- **按应用检索**：定位某个应用的私有数据目录、旧版本 APK 清理。
- **实时性**：前台原生监听（inotify 逐目录；内核支持时优先 **fanotify 单挂载点**，装不上自动退回），增量对账秒级完成，界面无缝刷新。

### 桌面端（Windows）

- **搜索整台手机**：镜像手机索引，首次整份、之后增量；支持与手机端相同的查询语法与筛选面板。
- **目录树浏览**：仿 WizTree 的可展开目录树，递归大小、占比条、详情窗格。
- **空间分析**：目录树表格 + 汇总数字/图块/图例，统计来自手机端索引。
- **快照**：一键保存当前索引为 `.vfsnap`，之后并排比较两次快照的增删改。
- **文件传输**：下载/上传（先写临时名、成功再改名），传输超时随时长放宽，关闭窗口前会确认。
- **CSV 导出**：把搜索结果或快照差异导出。
- **MCP**：`ViewFile.exe --mcp` 起本机控制服务，可读状态、检测/选择设备、切工作区、打开路径、跑搜索。
- **多设备**：插入已授权的手机自动选中；多台同时可用时在左下角「设备连接」切换。
- **自带 adb**：`adb\` 随包分发；电脑上已有 adb（PATH / SDK）时优先用它。

---

## 架构

```
手机（Android）                                  桌面（Windows）
Flutter UI ←→ Engine（Kotlin）                   Flutter UI
               ├─ SQLite 索引库（entry/dir）      ├─ DesktopIndex（镜像）
               ├─ 内存 SoA（base + 尾部 + 墓碑）  ├─ 搜索线程（独立 isolate）
               ├─ 原生监听（inotify / fanotify）  ├─ 快照存储（.vfsnap）
               └─ DesktopCompanion（socket）      └─ MCP（--mcp）
                        └──────── USB / ADB ────────┘
```

- **索引**：SQLite 是账本；内存里是 SoA（平行数组 + 名字池 + 名字序排列 + 欧拉区间），搜索与「列目录」都跑在它上面。
- **增量**：同步、改名/移动/删除都会组装成 `IndexDelta` 直接补进内存索引（追加尾部行 / 墓碑 / 覆盖记录），按名归并出结果；攒到阈值才整份折叠一次。
- **懒重建**：同步提交只置脏；真正折叠发生在有人要读时（搜索、桌面取帧、列目录），没人读就不重建。
- **桌面镜像**：手机端发布索引帧（整份 + 增量），桌面端应用后本地搜索；文件操作走 ADB。
- **监听**：inotify 逐目录（受 32,768 目录预算限制，覆盖不足时按 1/16 容差接受并靠周期性全量补齐）；内核支持时优先 fanotify 单挂载点，覆盖整片区域。

---

## 性能（真机实测，一加 PLC110 / Android 17 / 44 万条）

| 指标 | 数值 |
| --- | --- |
| 索引载入（44 万条） | 1.0–1.2 s |
| 桌面端启动 → 拿到索引 | 4.4–5.1 s |
| 桌面端搜索中位数 | 15–31 ms（26.6 万命中首搜约 1.3 s） |
| 手机端单键搜索（边打字边搜） | 49–71 ms（含 23.6 万命中那档） |
| 手机端分页渲染 | 0.01–0.08 ms |
| 新建/删除文件 → 桌面可见 | 0.25–1.4 s（10/10 全部及时） |
| 前台闲置 3–6 分钟 | 内存索引重建 **0 次**，CPU **1.15%–3.9% 单核** |
| 关闭窗口 | 0.37–0.59 s |

> fanotify 在 PLC110 上返回 `Function not implemented`（该机内核未编 fanotify），程序按设计立刻退回 inotify，无回归。

---

## 安装与使用

1. **手机端**：安装 APK，首次启动授予「所有文件访问权限」并建立索引（可选 Shizuku/Root 以覆盖更多目录）。
2. **桌面端**：解压 `ViewFile-Windows-x64-*.zip`，运行 `ViewFile.exe`。
3. **连接**：手机开启 USB 调试，插上电脑并在手机上授权；桌面端会自动识别设备并导入索引。
4. 想用 MCP：`ViewFile.exe --mcp`，再按 `mcp\README.md` 接到支持 stdio 的 MCP 客户端。

详细操作见 `docs/USER_GUIDE.md`（桌面端）与 `desktop/README.md`。

---

## 构建与测试

```bash
# 手机端
flutter test && flutter build apk --release

# 安卓 JVM 单元测试（需要 JDK 21）
cd android && ./gradlew :app:testDebugUnitTest

# 桌面端
cd desktop && flutter test && flutter build windows --release
```

当前测试规模：桌面 **63**、手机 Flutter **44**、安卓 JVM **159**、MCP **4**；两端 `flutter analyze` 无问题。
桌面端界面渲染校验：`flutter test tool/visual_qa/visual_qa_test.dart --dart-define=VF_VISUAL_OUT=<目录>`（把真实控件树按 1.25 倍渲染成图，字体与图标来自真实包）。

---

## 已知限制

- 桌面端只有 Windows。
- fanotify 需要内核支持；不支持时退回 inotify，特权区里不在 32,768 个监听清单内的目录最多要等 5 分钟（手动「立即同步」不受限）。
- 手机端「边打字边搜」每个键仍是全索引扫描，命中数越大越接近 50 ms。
- 界面上的改名/移动/删除在子树超过阈值（44 万条时约 5.5 万行）时回退到整份重建。
- 快照读取有上限（2 GiB / 500 万条），可用「取消」中止。
- Android 包是 debug 签名。

## 许可

代码与文档的许可见仓库中的 `LICENSE`；随包字体（Inter、Noto Sans SC）按 SIL OFL 1.1 分发，`licenses\` 内有全文；随包 adb 为官方 Platform Tools 的一份拷贝。
