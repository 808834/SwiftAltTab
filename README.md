# SwiftAltTab — macOS 原生窗口切换器

仿 Windows Alt+Tab 的 macOS 窗口切换器：**按住 Option 呼出面板，Tab / 方向键循环窗口，松开 Option 或回车确认切换，Esc 取消**。

工程栈：纯 Swift + AppKit，`swiftc` 多文件直接编译（无 SPM、无 Xcode 工程），链接私有框架 `SkyLight`，仅面向 Apple Silicon（`arm64-apple-macos13.0+`）。代码与注释统一保持中文。

## 特性

- **按窗口 MRU 排序与快切零闪烁**：默认选中第 2 项（上一个窗口），快速敲击 `Option+Tab` 并松开（`120 ms` 内）直接切换窗口而不渲染面板，彻底消除闪屏；按住超过 `120 ms` 或继续按第 2 下 `Tab` / 导航键时立即弹出面板。顺序通过 `AXObserver` 增量维护并持久化到 `UserDefaults`，重启后保持。
- **跨空间与全状态覆盖**：覆盖当前空间、其他桌面空间、最小化、已隐藏应用与全屏空间窗口（各有角标区分）；确认后自动恢复最小化、自动切换到目标空间，且**只抬起目标窗口**而非该应用的全部窗口。
- **集成 MS Edge 最近 3 个标签页**（默认开启，可在菜单栏按用户切换）：仿 Windows 11 原生 `Alt+Tab` 体验，将 Microsoft Edge（`com.microsoft.edgemac`）最近访问的最多 3 个网页标签页按全局访问时间混排进切换列表，单窗口内也可直接用 `Option+Tab` 往返切标签，且为每个最近访问过的标签独立保留网页预览缩略图（未授权自动化或关闭开关时自动退回单窗口模式）。
- **再次点击 Dock 图标最小化**（默认开启，可在菜单栏按用户切换）：普通左键点击前台应用的 Dock 图标，仅最小化当前桌面上的焦点普通窗口；若首次点击正在激活应用或恢复窗口，动画期内（`1.2 s` 内）再次点击同一图标会记住意图并在窗口可操作时立即最小化（中途切应用、按键或再次点击即取消）。启动、恢复、全屏窗口、右键、长按、拖动及带修饰键点击均保留系统原行为。
- **悬停 Dock 图标预览窗口**（默认开启，可在菜单栏按用户切换）：仿 Windows 任务栏体验，鼠标悬停在 Dock 应用图标上时，在图标上方（或左/右侧）将应用打开的所有窗口水平并列预览；窗口较多时自动等比缩放保持单行并列，支持单击卡片直接切换到目标窗口（自动恢复最小化、跨空间定位并仅抬起该窗），悬停卡片右上角亦可一键关闭单窗。
- **可靠热键与无感降级**：主路径用 `CGEventTap` 拦截 `Option+Tab` 并检测松开 `Option`；缺少辅助功能权限时自动降级为 Carbon 热键 + `ModifierWatchdog` 免权限轮询，授权后 2 秒内自动热升级，无需重启。
- **平铺预览面板**：毛玻璃圆角卡片 + 窗口缩略图预览，最多平铺 4 行，超出滚动；支持 `Tab` / `Shift+Tab`、`←` `→`、`↑` `↓`（跨行）、`1-9`/`0` 直达、`Return` 确认、`Esc` 取消。
- **多用户开箱即用**：无 Dock 图标（菜单栏驻留），安装到 `/Applications` 后支持按用户独立开启开机自启，且本机其他用户共享系统级 TCC 授权，无需重复授权。

> ⚠️ 本工具占用 `Option+Tab`。同时运行 **AltTab.app** 会产生热键冲突，请先退出 AltTab；热键异常时也请先排查 Karabiner-Elements、BetterAndBetter 等改键工具。

---

## 构建、运行与安装

`build.sh` 通过 `find Sources -name '*.swift'` 自动收集源文件，新增源码文件无需修改脚本。

```bash
# 日常开发迭代（-Onone，约 4 秒）
bash build.sh dev
bash Tools/run_dev.sh          # 退出当前会话冲突实例、对齐签名、跑完回归自检并启动 build/SwiftAltTab.app

# 正式构建与全机安装（-O 全模块优化）
bash build.sh
bash Tools/install.sh          # 对齐签名、回归自检、备份旧版到 build/backup.* 并原子替换 /Applications/SwiftAltTab.app

# 受限环境（无法访问登录钥匙串的终端/沙盒）分步发布
bash build.sh stage-release    # 仅编译暂存到 build/release/SwiftAltTab.app
bash Tools/install.sh --staged # 回到桌面登录会话，用原证书签名并原子安装
```

**暂存区与发布副本隔离**：`build/` 是开发暂存区，`/Applications/SwiftAltTab.app` 是全机共享的正式版。两者使用同一签名身份（TCC 视作同一应用），排查问题时务必先确认当前运行的是哪一份二进制：

```bash
pgrep -fl "MacOS/SwiftAltTab"
```

终止进程时统一匹配 `"SwiftAltTab.app/Contents/MacOS/SwiftAltTab"`（若匹配 `"SwiftAltTab/build"` 会漏掉相对路径 `./build/...` 启动的实例，导致后续 `open` 只是激活旧进程而非启动新二进制）。

**开机自启限制**：菜单栏「开机自启」基于 `SMAppService`，系统绑定的是**具体路径**。仅从 `/Applications` 启动时允许开启（见 `LaunchAtLogin.swift`），防止把 `build/` 中随时被覆盖的开发版注册为登录项；若系统置为待批准状态，点击菜单项会直接跳转到系统设置「登录项」。

---

## 代码签名、TCC 权限与跨机迁移

### 签名策略（功能级约束）

TCC 按代码签名的「指定要求（designated requirement）」识别应用。`ad-hoc` 签名的指定要求是二进制 `cdhash`，**每次重编译都会改变**，导致已授予的权限立即失效；使用固定自签名证书后，指定要求变为 `identifier "com.junru.SwiftAltTab" and certificate leaf = H"<SHA1>"`，跨重编译与移动路径均持久有效。

`build.sh` 的签名优先级：
1. **复用已安装版证书指纹**：若 `/Applications/SwiftAltTab.app` 已使用证书签名，`build.sh` 会在**编译前**调用 `Tools/sign_like_installed.sh --check` 按原证书 SHA-1 指纹核对钥匙串私钥；找不到时直接中止编译，绝不覆盖 `build/` 或静默退回 `ad-hoc`。编译后做新旧双向签名要求校验。
2. **按名称查找自签名证书**：尚无已安装证书版时，查找 `$SWIFTALTTAB_IDENTITY`（默认 `SwiftAltTab Self Signed`）。首次在一台新机器从零构建前运行一次 `bash Tools/make_cert.sh`。
3. **回退 `ad-hoc` 并告警**：仅在既无已安装证书版、钥匙串也无自签名证书时回退。

### 权限模型

| 权限 | 必需性 | 用途 | 生效与排查特性 |
|---|---|---|---|
| **辅助功能** | **硬性必需** | 枚举/操控 AX 窗口、读取标题、全局捕获 `Option+Tab`、识别 Dock 图标 | 授权后 **2 秒内热生效，无需重启**；缺失时菜单栏图标变橙色并弹出引导窗 |
| **屏幕录制** | 可选 | 抓取窗口预览缩略图（缺失时退回应用图标占位） | 系统限制：**授权后必须重启进程才生效**；必须经 LaunchServices（`open`）启动才拿得到权限，终端直接运行二进制因责任进程归属终端而无权限 |
| **自动化（Edge）** | 可选 | 读取与切换 MS Edge 最近 3 个标签页（Apple Events） | 首次检测到 Edge 运行时由系统弹窗询问一次；拒绝或关闭菜单开关时自动退回单窗口模式（`tccutil reset AppleEvents com.junru.SwiftAltTab` 可重置） |

- **机器级共享**：辅助功能与屏幕录制存储在系统级 `/Library/Application Support/com.apple.TCC/TCC.db`，`access` 表主键不含用户维度且只认 `identifier + certificate leaf`。安装到 `/Applications` 后本机其他用户无需重复授权；反之，**一旦丢失原证书或回退 `ad-hoc`，本机所有用户会同时失去权限**。
- **重置与核对**：
  ```bash
  codesign -dr - build/SwiftAltTab.app                 # 核对指定要求（应含 certificate leaf 而非 cdhash）
  tccutil reset Accessibility com.junru.SwiftAltTab
  tccutil reset ScreenCapture com.junru.SwiftAltTab
  ```

### 迁移到新 Mac

证书私钥存于登录钥匙串，只拷项目目录带不走签名身份：

```bash
# 1. 旧机导出单张项目证书与私钥（自动过滤钥匙串中其他项目的私钥；*.p12 已在 .gitignore 忽略）
bash Tools/export_cert.sh

# 2. 将项目目录与生成的 SwiftAltTabSigning.p12 拷至新机（Apple Silicon, macOS 13.0+）
# 3. 新机导入证书并构建安装
bash Tools/import_cert.sh
bash build.sh && bash Tools/install.sh
```

若仅拷贝已签名的 `.app` 直接使用而不重新编译，经 AirDrop / 网盘传输后需先清除隔离属性：`xattr -dr com.apple.quarantine /Applications/SwiftAltTab.app`。

---

## 回归测试与诊断命令

`Tools/run_dev.sh` 与 `Tools/install.sh` 会自动执行前两条纯逻辑回归测试；改动相关模块后必须跑通：

```bash
B=build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab

# 纯逻辑回归测试（在 NSApplication 初始化前直接运行退出，无需图形会话与辅助功能权限）
$B --mrutest     # MRU 对账、缺席容忍、墓碑恢复与无 wid 别名归并回归测试（改 WindowStore / WindowReducer / AppRecord 必跑）
$B --docktest    # Dock 点击手势、连续点击意图、PendingActivation 状态机与窗口选择回归测试（改 DockClickMinimizer / EventTap 必跑）

# 运行中实例诊断（通过 DistributedNotificationCenter 查询活进程 —— 排查 MRU 顺序严禁新起进程看 bootstrap）
$B --dump-mru    # 转储当前运行实例的实时 MRU 顺序
$B --reconcile   # 触发当前运行实例立即执行一次全量对账

# AX 与窗口过滤实测（需辅助功能权限）
$B --list        # 打印过滤后的窗口列表与空间/最小化/隐藏状态
$B --diagnose    # 打印全部 AX 窗口的 role/subrole/level/按钮与「补发现」标记（改 WindowFilter 前必跑）
$B --identtest   # 校验 AXUIElement 多次枚举的相等性、哈希与远程 token 去重一致性
$B --debug       # 启动后自动呼出面板

# 图形与截图诊断（必须先终止已有实例再走 open 启动，否则 open 只会激活旧实例而不传递 --args）
pkill -f "SwiftAltTab.app/Contents/MacOS/SwiftAltTab" || true
open build/SwiftAltTab.app --args --captest       # 对比 CGWindowListCreateImage 与 CGSHWCaptureWindowList 实测覆盖率
open build/SwiftAltTab.app --args --export-panel  # 导出面板渲染图以核对 UI 布局
```

通过 `open` 启动时 `NSLog` 不会输出到当前终端，所有运行日志与诊断产物均按用户隔离写入 `~/Library/Logs/SwiftAltTab/`（含 `SwiftAltTab.log`、`captest.txt`、`panel.png`、`mru-<PID>.txt`）：

```bash
tail -f ~/Library/Logs/SwiftAltTab/SwiftAltTab.log
```

---

## 架构与模块划分

整体采用单向数据流，展示层、编排层与纯状态归约严格分离：

```
CGEventTap / Carbon ─→ HotkeyEvent ─→ SwitcherController（面板状态机与输入分发）
                                            │ 开始 / 结束展示周期
                                            ↓
                                      SwitcherSession（冻结不可变 Card 快照 / 下标回传确认）
                                            ↓
                                      WindowStore（主线程观测编排 + FocusCoordinator 激活代次控制）
                                            │ 纯函数式状态变换
                                            ↓
                                      WindowReducer（MRU 序列 / 缺席计数 / 墓碑恢复 / 对账代次）
                                            ↑ 增量事件与并发快照
                               AppRecord（单应用 AX 上下文 + AXObserver + 别名归并）
                                            ↑ 后台同步 IPC
                                      AXWorker（AXObserver 专用 RunLoop 线程 + 并发枚举超时队列）
```

- **输入与会话隔离**（`HotkeyEngine.swift`, `InputCoordinator.swift`, `EventTapHotkeyEngine.swift`, `HotkeyManager.swift`, `ModifierWatchdog.swift`, `DockClickMinimizer.swift`, `DockHoverPreview.swift`, `ActiveConsoleSession.swift`）：`InputCoordinator` 负责主路径（`EventTapHotkeyEngine`）与降级路径（`CarbonHotkeyEngine`）切换及热升级，向上统一输出 `HotkeyEvent`。`DockClickMinimizer` 与 `DockHoverPreview` 用只读全局鼠标监听分别实现 Dock 再次点击最小化及仿 Windows 多窗口水平并列悬停预览。`ActiveConsoleSession` 确保快速用户切换下只有当前活跃控制台会话响应输入。
- **窗口模型与焦点编排**（`WindowStore.swift`, `WindowReducer.swift`, `FocusCoordinator.swift`, `EdgeTabStore.swift`, `AppRecord.swift`, `AXWindow.swift`, `AXPrivate.swift`, `AXWorker.swift`, `SpaceProbe.swift`, `MRUStore.swift`）：`SpaceProbe` 在后台队列合并采集 `.optionOnScreenOnly`（可见性与 z-order）及 `.optionAll` + `CGSCopySpacesForWindows`（跨空间存活三态），同时提供 `onScreenBlocking()` 供 Dock 点击后台直读当前屏幕而不阻塞在对账队列之后。`AppRecord` 负责单应用枚举、远程 token 补发现与 `CGWindowID`/结构签名别名归并。`EdgeTabStore` 在独立常驻 OSA 线程上事件驱动同步 MS Edge 标签快照，与物理窗口按全局 `usageClock` 混排最近 3 个标签页。`FocusCoordinator` 串行化激活意图并屏蔽旧意图的晚到回声通知。
- **面板 UI 与缩略图**（`SwitcherSession.swift`, `SwitcherController.swift`, `SwitcherUI.swift`, `WindowThumbnail.swift`, `CGSPrivate.swift`）：`SwitcherSession` 在呼出瞬间冻结 `[Card]` 展示数据，UI 层不持有可变 `AXWindow`；`WindowThumbnail` 提供线程安全的 TTL + LRU 缩略图缓存与后台预热。
- **生命周期与辅助脚本**（`main.swift`, `AppDelegate.swift`, `Permissions.swift`, `OnboardingWindow.swift`, `LaunchAtLogin.swift`, `Diagnostics.swift`, `Log.swift`；以及 `build.sh` 与 `Tools/` 下的 `install.sh`、`run_dev.sh`、`sign_like_installed.sh`、`make_cert.sh`、`export_cert.sh`、`import_cert.sh`、`make_icon.sh`、`make_icon.swift`）：修改 `Tools/make_icon.swift` 后执行 `bash Tools/make_icon.sh` 可重新生成 `Resources/AppIcon.icns`。

---

## 核心工程不变量

修改代码时必须遵守以下不变量（均由真实故障沉淀，改动后用 `--mrutest` / `--docktest` 验证）：

1. **AX 调用严禁上主线程，且必须设 0.25s 超时**：无响应应用会阻塞同步 AX Mach IPC 超过 2 分钟。所有 `AXUIElement`（含应用元素与远程 token 构造出的窗口元素，后者不继承应用超时）创建后立即 `setMessagingTimeout(0.25)`，只在 `AXWorker` 后台线程/并发队列调用，整轮枚举再由 `DispatchGroup` 硬超时（正常 0.35s）兜底。
2. **可拦截的 `CGEventTap` 只订阅键盘事件，绝不碰鼠标事件**：`EventTapHotkeyEngine.keyboardMask` 严格限定为 `keyDown`、`keyUp`、`flagsChanged`，且在面板未显示、无修饰键持有时对普通按键直接快速放行；Dock 鼠标点击仅通过 `NSEvent.addGlobalMonitorForEvents` 只读副本观察，确保任何情况下都不会卡住或吞掉系统鼠标点击。
3. **严格区分 `axWindows()` 的 `nil`（读取失败）与 `[]`（成功但当前空间无窗）**：`applySnapshots` 收到 `nil` 时一个窗口都不能删；收到 `[]` 时仍不能直接判死——窗口在其他 Space（含全屏 Space）时 `kAXWindows` 也会返回 `[]`，必须结合同轮 `SpaceProbe.refresh()` 的存活结果：CG 确认仍在任一 Space 或 CGS 查询未知（`.unknown`）时均保留，仅在 AX 与 CG 同时确认缺席时才计入缺席轮数。
4. **缺席容忍与墓碑原位恢复**：Electron / JVM 应用高负载下会瞬时返回空列表或重建 AX 元素。`WindowReducer` 连续 3 轮确认缺席才调用 `evict` 移除并立墓碑（优先按 `pid#wid`，无 `wid` 时退回标题+角色+按钮能力+取整 frame 签名，TTL 600 秒）；窗口重新出现时 `insertIfNeeded` 消费墓碑恢复原 MRU 位次，只有真正的新窗口才追加到末尾。
5. **无 `CGWindowID` 的 AX 别名只允许在全量枚举中双向唯一归并**：`AppRecord.merge(_:isFullEnumeration:)` 优先按 `CGWindowID` 归并孪生 AX 元素（如微信）；两侧都无 `wid` 时，仅在 `isFullEnumeration == true`、旧窗口本轮缺席、且新旧候选结构签名+frame 呈**双向唯一**（1 对 1）匹配时才合并，单条增量 AX 通知（`isFullEnumeration == false`）绝不合并无 `wid` 窗口，防止两个新建同名 `Untitled` 窗口被压扁成一个。
6. **`WindowStore` 状态主线程限定**：所有 `AXObserver` 回调、后台枚举结果与 `NSWorkspace` 通知（注意必须订 `NSWorkspace.shared.notificationCenter` 而非 `NotificationCenter.default`）一律切回主线程后再读写 `WindowStore`。
7. **`kAXFocusedWindow` 必须带回退**：iTerm2、Telegram、DataGrip、Lightroom、Activity Monitor 等常读不到 `kAXFocusedWindow`，依赖焦点窗口的逻辑必须有 `kAXMainWindow` 或当前屏幕 `zOrder` / MRU 回退。
8. **窗口过滤规则基于实测特征**：`role == AXWindow` 且（`subrole == AXStandardWindow` **或** `hasMinimizeButton == true`）。大量应用的普通文档窗口 `subrole` 报 `AXDialog`（如 Typora、Lightroom、Telegram），而真正的模态对话框没有最小化按钮，第二条判定不可省略；同时需结合 `SpaceProbe` 确认窗口位于普通层 `level == 0`。
9. **面板展示快照不可变与 `freezeOrdering`**：`SwitcherSession.begin()` 冻结不可变 `[Card]` 与同下标目标数组，控制器只回传选中下标，面板打开期间的对账不会篡改已渲染卡片。`freezeOrdering` 期间禁止 `touch` 把窗口提到队首，但 `insertIfNeeded` 仍正常消费墓碑将失而复得的窗口恢复到后台模型的原位次。
10. **激活目标冻结与 `AXObserver` 纯值 `refcon`**：`FocusCoordinator` 在主线程把目标 `AXUIElement` 冻结进值类型 `Target`，后台激活闭包绝不再去读可能被别名合并改写的 `AXWindow.axElement`；最新意图执行后 2 秒内屏蔽旧进程回声通知，若过期操作已改动屏幕层级则至多触发一次修复。`AXObserver` 的 `refcon` 只传 `pid` 整数，绝不传对象指针以防悬垂崩溃。
11. **Shell 脚本中文标点变量展开必须加花括号**：macOS 自带 `bash 3.2` 会把紧挨变量名的多字节中文标点首字节当成变量名（导致 `unbound variable`），一律写 `${DEST}…` 而非 `$DEST…`。

---

## 四个私有 API 与系统升级自检

均通过 `@_silgen_name` 直接绑定符号（若未来系统移除符号会在链接/启动期直接暴露，不会运行期野指针崩溃）；前两个有公开 API 回退，后两个失效时仅退化为「未访问过的其他 Space 窗口暂不预发现」：

- `_AXUIElementGetWindow`（`AXPrivate.swift`）：`AXUIElement` → `CGWindowID`，桥接可操控的 AX 世界与可截图/判空间的 CGWindow 世界。
- `CGSHWCaptureWindowList`（`CGSPrivate.swift`）：跨空间及最小化窗口缩略图抓取（`CGWindowListCreateImage` 与 `ScreenCaptureKit` 均无法抓取最小化窗口，且该接口返回名义分辨率，内存开销约为 Retina 图的 1/4）。
- `_AXUIElementCreateWithRemoteToken`（`AXPrivate.swift`）：按 `pid + 'coco' + 递增元素 ID(0..<8192)` 直接探测构造 AX 元素，绕过 `kAXWindows` 静默省略其他 Space 窗口的限制（连续 3 次超时即中止以防卡死应用拖慢枚举）。
- `CGSCopySpacesForWindows`（`CGSPrivate.swift`）：查询窗口所属 Space 列表；空数组代表已 `orderOut` 的残留隐藏窗（如微信后台隐藏窗、已关闭对话框），用于剔除暴力枚举翻出的幽灵窗口。

升级 macOS 大版本后，依次运行 `--identtest`、`--captest`、`--diagnose`（检查「补发现」计数）复测上述假设。关于 macOS 窗口切换底层机制的完整调研报告见 [docs/macOS_AltTab_Mechanisms.md](docs/macOS_AltTab_Mechanisms.md)。

## 许可

MIT，见 [LICENSE](LICENSE)。
