# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目性质

仿 Windows Alt+Tab 的 macOS 窗口切换器。纯 AppKit + `swiftc` 手动编译多文件，**没有 SPM、没有 Xcode 工程**。
arm64-only，macOS 13.0+。中文注释风格，保持一致。

## 常用命令

```bash
bash build.sh dev        # 开发构建（-Onone，约 4 秒）—— 迭代时一律用这个
bash build.sh            # 正式构建（-O 全模块优化，2 分钟以上）
bash Tools/install.sh    # 安装到 /Applications（供本机所有用户）
```

**`build/` 是构建暂存区，`/Applications` 是发布副本。** 两者签名相同 → TCC 视作同一个 app，
所以很容易「以为在测 A、系统跑的是 B」。开发迭代只动 `build/`，确认没问题了才 install。
排查时先确认在跑哪一个：`pgrep -fl "MacOS/SwiftAltTab"`。

`build.sh` 用 `find Sources -name '*.swift'` 自动收集源文件，新增文件**不需要**改脚本。
链接了私有框架 SkyLight（`-F /System/Library/PrivateFrameworks`）。

没有测试套件。验证靠下面这组内建诊断命令。

## 诊断命令（排查问题的主要手段）

```bash
B=build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab

$B --list        # 过滤后的窗口列表
$B --diagnose    # 每个 AX 窗口的 role/subrole/level/按钮 —— 改过滤规则前先跑这个；「补发现」= 其他 Space 上靠暴力枚举找到的
$B --identtest   # 校验 AXUIElement 的相等性/哈希（整个窗口模型的地基）
$B --mrutest     # MRU 不变量回归测试（手工快照喂真实对账逻辑，无 AX 调用）—— 改 WindowStore 后必跑
$B --dump-mru    # 打印**运行中实例**的 MRU 顺序
$B --reconcile   # 让运行中实例做一次全量对账

# 这两个必须走 LaunchServices 启动，否则拿不到屏幕录制权限
open build/SwiftAltTab.app --args --captest      # 两种截图 API 的实测对比
open build/SwiftAltTab.app --args --export-panel # 面板渲染图（改 UI 后用它核对布局）

# 全部运行产物都在这个目录（按用户隔离，早期写 /tmp 会在多用户下互相抢占）
#   SwiftAltTab.log  运行日志      mru-<请求PID>.txt   MRU 转储
#   captest.txt      截图能力实测   panel.png 面板渲染图
tail -f ~/Library/Logs/SwiftAltTab/SwiftAltTab.log
```

**排查纪律**：MRU / 窗口状态类问题必须看**活着的进程**（`--dump-mru` 走分布式通知）。
新起一个进程只会得到一份全新 bootstrap 出来的顺序，看不到真正的问题。

杀实例时用 `pkill -f "SwiftAltTab.app/Contents/MacOS/SwiftAltTab"`。
用 `pkill -f "SwiftAltTab/build"` 会漏掉以相对路径 `./build/...` 启动的实例，
残留旧实例会让 `open` 只是激活它而不启动新版，导致测的其实是旧二进制。

## 签名是功能的一部分，不是打包细节

TCC 按代码签名的「指定要求」识别应用。ad-hoc 签名的要求是二进制 cdhash，
**每次重新编译都变** → 已授予的辅助功能权限立刻失效。
所以 `build.sh` 优先用自签名证书 `SwiftAltTab Self Signed`（要求变成 `identifier + certificate leaf`，跨重建稳定），
找不到才回退 ad-hoc 并告警。

```bash
bash Tools/make_cert.sh      # 首次：创建证书
bash Tools/export_cert.sh    # 迁移新机：导出（只导本项目那张，不带走钥匙串里其他项目的私钥）
bash Tools/import_cert.sh    # 新机导入
codesign -d --requirements - build/SwiftAltTab.app   # 核对：应含 certificate leaf 而非 cdhash
```

## 架构

数据流是单向的，跨文件理解的关键在这里：

```
CGEventTap ─→ HotkeyEvent ─→ SwitcherController（展示与输入）
                                    │  开始 / 结束展示周期
                                    ↓
                              SwitcherSession（冻结排序 / 展示快照 / 对账 / 确认）
                                    ↓
                              WindowStore（观测与编排层，主线程限定）
                                    │ 纯状态变换
                                    ↓
                              WindowReducer（MRU / 墓碑 / 缺席计数 / 对账代次）
                                    ↑ 增量事件
                       AppRecord（每 app 的 AX 上下文 + AXObserver）
                                    ↑ 后台 AX 调用
                              AXWorker（AX 专用线程 + 并发队列 + 超时预算）
```

**输入层**：`InputCoordinator` 选路径 —— 有辅助功能权限走 `EventTapHotkeyEngine`（可吞事件、能收到松开 Option），
否则降级 `CarbonHotkeyEngine`；权限恢复后 2 秒内自动升级。两条路径都产出同一套语义化的 `HotkeyEvent`，
状态机不关心底层。`ModifierWatchdog` 轮询 `CGEventSource.flagsState`（**免 TCC 权限**）兜底「松开 Option」。

**窗口模型**：窗口身份与属性以 AX 为准，但 AX 有一个盲区 —— **`kAXWindows` 只返回当前 Space 上的
窗口和最小化窗口**，其他 Space（含全屏 Space）上的窗口被静默省略，返回的还是「成功、空列表」
（2026-08 两侧实测：在桌面时 IINA 的全屏窗 AX=0；切进全屏 Space 后反过来桌面上所有应用 AX=0）。
所以 `SpaceProbe` 在专用队列上合并读取：`cached()` 只读上一份结果，`refresh()` 交付同一轮
`.optionOnScreenOnly` 的可见/z-order 与 `.optionAll` + `CGSCopySpacesForWindows` 的跨 Space 存活三态。
对账时 AX 没列但 CG 确认仍在 Space 的不算缺席；CGS 不可回答时也只能延后删除。这里有而模型不认识的，交给 `AppRecord.enumerateBlocking`
用远程 token 暴力枚举把 AX 元素找出来（同一窗口可能以**不相等**的元素出现；`AppRecord` 以 CGWindowID
归并，拿不到 wid 时只接受唯一、结构签名和 frame 都一致的候选，并延迟清理旧 alias）。

**UI**：`SwitcherController` 只是状态机 + 面板装配；`SwitcherUI` 提供卡片与扁平网格。
列表是平铺 MRU（不按应用分组 —— 分组会打断 MRU 顺序，两者语义冲突）。`SwitcherSession`
在展示开始时把标题、窗口号、尺寸和显示状态冻结成不可变卡片；控制器仅回传所选下标，运行时
`AXWindow` 的解析与有效性检查留在会话中，因此面板期间的 AX 对账不会把已画出的卡片改成另一版窗口。

## 必须遵守的不变量

违反这些会引入难以复现的间歇性 bug，都是踩过坑得来的：

1. **AX 调用会长时间阻塞**（实测对无响应应用超过 2 分钟）。每个 app 元素创建时立刻
   `setMessagingTimeout(0.25)`；AX 调用只在 `AXWorker` 队列上做，**绝不在主线程**；
   整轮枚举另有 `DispatchGroup` 硬超时。

2. **`axWindows()` 返回 `nil` = 读取失败，`[]` = 确实没窗口 —— 两者必须区分。**
   把失败当成空会误删该应用全部窗口，下一轮再加回来时被追加到 MRU 末尾，
   表现为「刚用过的窗口跑到最后一个」。`applySnapshots` 收到 nil 时**一个都不能删**。
   而且 **`[]` 也不等于「窗口没了」**：窗口在别的 Space 上时 AX 就是返回 `[]`，
   必须使用同轮 `SpaceProbe.refresh()` 的存活快照：CG 明确仍在 Space 的不算缺席，CGS 无法回答
   也不算缺席（否则全屏视频窗口会时隐时现，或 WindowServer 短暂故障时误删）。

3. **`insertIfNeeded` 默认追加到末尾。** 任何「先删后加」的路径都会丢失 MRU 位置。
   删除前先想清楚是不是真的该删；`WindowReducer` 容忍两轮可信缺席，`removeWindow` 会立墓碑
   （pid+CGWindowID → 原位次），窗口回归时恢复原位而不是追加。
   背景：自带无障碍实现的应用（Electron 的 Orca/Edge、JVM 的 IDEA）重负载下会
   **快速返回错误答案**（瞬时空窗口列表/元素失效）；慢速超时有 nil 判定和 0.35s
   预算拦着，快速谎言只能靠缺席容忍 + 墓碑兜底。改这里先跑 `--mrutest`。

4. **`WindowStore` 的全部状态主线程限定。** AX 回调、NSWorkspace 通知一律 hop 到主线程再改。

5. **`kAXFocusedWindow` 对很多应用读不出来**（实测 iTerm2 / Telegram / DataGrip / Lightroom /
   Activity Monitor）。任何依赖它的逻辑都必须有回退，不能读不到就静默什么都不做。

6. **窗口过滤规则是测出来的，不是猜的**：`subrole == AXStandardWindow` **或** 有最小化按钮。
   第二条不可省 —— 大量应用把普通文档窗口的 subrole 报成 `AXDialog`，只按 subrole 过滤会误杀；
   而真正的模态对话框没有最小化按钮。改规则前先跑 `--diagnose` 看真实数据。

7. **面板可见期间 `freezeOrdering = true` 且使用不可变展示快照**，否则自身的切换动作会实时重排
   列表导致光标跳动，或使一张卡片的标题、缩略图和窗口号来自不同的对账版本。控制器只能回传快照
   下标，不能持有 `AXWindow` 决定激活目标。注意 `touch()` 里 `insertIfNeeded` 在 freeze 检查**之前**执行。

8. **AXObserver 的 refcon 只塞 pid 整数，绝不塞对象指针**，避免 AppRecord 释放后回调悬垂。

9. **开机自启只在从 `/Applications` 运行时可用。** `SMAppService` 注册的是**具体路径**，
   在 `build/` 里开启会把随时被下次构建覆盖的开发版本注册成登录项。
   判据是 `Bundle.main.bundlePath` 前缀，见 `LaunchAtLogin.swift`。

10. **shell 脚本里变量后紧跟中文标点必须加大括号**：`${DEST}…` 而非 `$DEST…`。
    macOS 自带 bash 3.2 会把多字节字符的首字节当成变量名的一部分，
    报 `unbound variable`。这个坑已经踩过两次。

## 四个私有 API

前两个有公开 API 回退路径；后两个失效时「其他 Space 的窗口」会退化成只有访问过该 Space 才出现。
都是 `@_silgen_name` 直接绑定，符号消失会在链接/启动期报错而非运行期崩溃。

- `_AXUIElementGetWindow`（`AXPrivate.swift`）—— AX 元素 → CGWindowID，是连接「可操控」与「可截图」
  两个世界的唯一途径。本机实测覆盖率 100%。
- `CGSHWCaptureWindowList`（`CGSPrivate.swift`）—— 抓最小化/其他空间窗口的预览。
  实测 20 个窗口里 `CGWindowListCreateImage` 只抓到 8 个（全是可见的），它抓到全部 20 个。
  换 ScreenCaptureKit 解决不了，SCK 同样抓不到最小化窗口。
- `_AXUIElementCreateWithRemoteToken`（`AXPrivate.swift`）—— 用 pid + 元素 ID 直接构造 AX 元素，
  从 0 暴力试探找出 `kAXWindows` 不肯列的其他 Space 窗口（AltTab 同款）。实测 macOS 15.6
  原生/Electron/JVM 都可用，2000 个 ID 约 0.03–0.09s；元素 ID 随 app 运行增长（IDEA 见过 972），上限 8192。
- `CGSCopySpacesForWindows`（`CGSPrivate.swift`）—— 窗口归属的 Space 列表。空数组 = orderOut 的隐形窗口
  （WeChat 的隐藏窗、关掉的对话框），没有它暴力枚举会把这些翻出来当真窗口。

升级 macOS 后用 `--identtest`（含 token 元素与列表元素的相等性检查）、`--captest`、`--diagnose`
（看「补发现」是否仍能找到其他 Space 的窗口）复测这些假设。

## 权限

辅助功能是**硬性必需**（窗口模型与可靠热键都依赖它），授权后**无需重启**即时生效。
屏幕录制是**可选**的（只影响缩略图），授权后必须重启进程才生效 —— 这是系统限制。

从终端直接运行二进制拿不到屏幕录制权限（TCC 按责任进程归属），必须 `open ... --args`。
同理 `NSLog` 在 `open` 启动时会丢失，所以诊断信息走 `Log.write` 落文件。

注意 `open` 见已有实例只会**激活**它而不带参数重启，所以跑 `--captest` / `--export-panel`
之前必须先 `pkill -f "MacOS/SwiftAltTab"`，否则测的是上一个实例。

**权限是机器级的**：辅助功能与屏幕录制存于系统级 TCC 库，其 `access` 表主键不含用户维度，
且存储的要求是 `identifier + certificate leaf`（不含路径）。所以装到 `/Applications` 后
本机其他用户开箱即用，无需重新授权；反过来说，**证书一旦丢失或回退 ad-hoc，
是所有用户同时失去权限**。
