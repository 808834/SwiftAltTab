# SwiftAltTab — macOS 原生 Alt-Tab 风格窗口切换器

仿 Windows Alt+Tab：**按住 Option 呼出面板，Tab / 方向键循环窗口，松开 Option 或回车确认切换，Esc 取消**。

核心手感与 Windows 一致：窗口按**最近使用顺序（MRU）**排列，面板默认选中**第 2 项**（也就是上一个窗口），
所以「按住 Option 敲一下 Tab 再松开」= 回到上一个窗口，连续做就是在两个窗口之间来回切。

## 特性

- 原生 Swift + AppKit 实现，零第三方依赖
- 窗口数据来自**辅助功能（AX）API**，只列出真正的文档窗口 —— 工具栏、浮动面板、隐形窗口都被过滤掉
- **MRU 排序**，通过 AXObserver 增量维护，切换过程中列表不会跳动；
  顺序会持久化到 UserDefaults，**重启应用后依然保持最近使用顺序**
- **精确切换到指定窗口**：自动恢复最小化窗口、自动切换到窗口所在的桌面空间，且只抬起目标窗口而非该应用的全部窗口
- 覆盖所有窗口：当前空间 + 其他空间 + 最小化 + 已隐藏应用，四种状态各有角标区分
- 毛玻璃悬浮面板 + 圆角卡片 + 缩略图预览；应用图标与窗口标题在预览图上方一行，
  同一应用的多个窗口可分辨
- 窗口多时自动换行，最多平铺 4 行，超出改为滚动，**不再截断列表**
- 输入层用 **CGEventTap**：Option+Tab 不会漏进前台应用，松开 Option 的判定可靠；
  缺少权限时自动降级为 Carbon 热键，授权后 2 秒内自动升级回来，无需重启
- 菜单栏状态项（无 Dock 图标），含开机自启开关
- 可安装到 `/Applications` 供本机所有用户使用，**其他用户无需重新授权**
- 键盘导航：`Tab` 前进、`Shift+Tab` 后退、`←` `→` 在序列上前后移动、
  `↑` `↓` 在网格的**行之间**移动、`1-9`/`0` 直达、`Esc` 取消、`Return` 确认

## 系统要求

macOS 13.0+（Apple Silicon）

## 构建

```bash
git clone https://github.com/<your-name>/SwiftAltTab.git
cd SwiftAltTab

# 只需运行一次：创建自签名代码签名证书
bash Tools/make_cert.sh

bash build.sh          # 正式构建（-O 全模块优化，2 分钟以上）
bash build.sh dev      # 开发构建（-Onone，约 4 秒），日常迭代用这个
```

产物：`build/SwiftAltTab.app`。`build.sh` 用 `find Sources -name '*.swift'` 自动收集源文件，
新增文件不需要改脚本。

> **为什么要先创建证书**：ad-hoc 签名（`codesign --sign -`）的「指定要求」是二进制的 cdhash，
> 每次重新编译都会变，系统 TCC 就认不出这还是同一个 app，**刚授予的辅助功能权限会立刻失效**。
> 换成固定的自签名证书后，重新构建不再需要反复授权。
>
> 若脚本失败，可手工创建：钥匙串访问 → 证书助理 → 创建证书 → 名称 `SwiftAltTab Self Signed`
> → 身份类型「自签名根证书」→ 证书类型「代码签名」。
>
> ⚠️ **装到 `/Applications` 之后，证书的影响面从"你自己"扩大到"本机所有用户"**：
> 证书一旦丢失、或 `build.sh` 回退到 ad-hoc 签名，指定要求就会从证书变成二进制哈希，
> **所有用户会同时失去已授予的权限**。请务必用 `Tools/export_cert.sh` 备份 `.p12`。

## 安装（供本机所有用户使用）

```bash
bash build.sh              # 正式构建，产物在 build/
bash Tools/install.sh      # 安装到 /Applications
```

`build/` 是**构建暂存区**，安装是独立的一步。这样日常 `bash build.sh dev` 高频迭代
不会把半成品推给正在使用的其他用户。

安装脚本会先终止当前会话中运行的实例，用 `ditto` 复制（`cp -R` 对 bundle 的扩展属性
与签名元数据处理不可靠），然后校验签名与「指定要求」。

**其他用户无需重新授权。** 「辅助功能」与「屏幕录制」记录在系统级 TCC 库
（`/Library/Application Support/com.apple.TCC/TCC.db`），其 `access` 表主键
`(service, client, client_type, indirect_object_identifier)` 不含用户维度；
且存储的要求是 `identifier + certificate leaf`，只认身份不认路径。
所以一次授权，全机通用，把 app 搬家也不会失效。

> 注意：其他用户会话中若已有旧实例在运行，会继续跑旧版本，直到该用户注销或手动退出。

### 开机自启

菜单栏图标 → 勾选「开机自启」。**每个用户各自开启**，互不影响。

只有从 `/Applications` 运行时该项才可用 —— `SMAppService` 注册的是具体路径，
在 `build/` 里开启会把随时被下次构建覆盖的开发版本注册成登录项。
未安装时该项置灰并说明原因。

若系统把该登录项置为待批准状态，菜单项会显示「待系统批准…」，点击可直接打开
系统设置的「登录项」面板。

## 使用

```bash
open build/SwiftAltTab.app            # 启动（无 Dock 图标，驻留菜单栏）

# 调试
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --list       # 打印过滤后的窗口列表
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --diagnose   # 打印每个 AX 窗口的 role/subrole/level，
                                                              # 用于核对过滤规则
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --dump-mru   # 打印**运行中实例**的 MRU 顺序
                                                              # （排查顺序问题必须看活着的进程，
                                                              #   新起一个进程只会得到全新 bootstrap 的结果）
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --identtest  # 校验 AXUIElement 的身份语义
                                                              # （窗口模型把它当字典键，必须相等且哈希一致）
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --mrutest    # MRU 不变量回归测试（不调用 AX，改 WindowStore 后必跑）
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --reconcile  # 让**运行中实例**做一次全量对账
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --debug      # 启动后自动呼出面板

# 导出面板渲染图，用于核对布局
open build/SwiftAltTab.app --args --export-panel && open ~/Library/Logs/SwiftAltTab/panel.png

# 截图能力实测（必须走 LaunchServices 启动，否则拿不到屏幕录制权限）
open build/SwiftAltTab.app --args --captest && cat ~/Library/Logs/SwiftAltTab/captest.txt
```

> ⚠️ 本工具使用 `Option+Tab`。若同时运行 **AltTab.app** 会冲突，请先退出 AltTab。
> 若系统里还装有 Karabiner-Elements、BetterAndBetter 等键盘工具，热键异常时请先排除它们的干扰。

## 权限

| 权限 | 必需性 | 用途 | 缺失时的表现 |
|---|---|---|---|
| **辅助功能** | **必需** | 枚举真实窗口、读窗口标题、精确切换/恢复窗口、全局捕获 Option+Tab | 无法工作；菜单栏图标变橙色并弹出引导窗 |
| 屏幕录制 | 可选 | 生成窗口预览缩略图 | 预览图以应用图标代替，其余功能正常 |

首次启动会弹出权限引导窗，在系统设置里勾选后**无需重启**即可生效（窗口里的状态灯会实时变绿）。
屏幕录制授权后需要重启 App 才会生效，这是系统限制。

菜单栏图标 → 「权限设置…」可随时重新打开引导窗。

调试权限问题：

```bash
tccutil reset Accessibility com.junru.SwiftAltTab
tccutil reset ScreenCapture com.junru.SwiftAltTab
codesign -d --requirements - build/SwiftAltTab.app   # 查看当前的「指定要求」
# 运行日志（诊断间歇性问题的主要依据）
tail -f ~/Library/Logs/SwiftAltTab/SwiftAltTab.log
```

日志会记录：输入层模式、窗口模型就绪情况、**AX 枚举读取失败**、窗口被移除、
以及重复窗口被丢弃。遇到「窗口顺序不对」「缩略图重复」这类间歇性问题时，
先看这个文件。注意 `NSLog` 在通过 LaunchServices 启动时是取不到的，所以才写文件。

## 迁移到新 Mac

前提：新机是 **Apple Silicon**（只编了 arm64）且 **macOS 13.0+**。

```bash
# ① 旧机：导出签名证书（只导出本项目这一张，不会带走钥匙串里其他项目的私钥）
bash Tools/export_cert.sh

# ② 把整个项目文件夹（含刚生成的 SwiftAltTabSigning.p12）拷到新机

# ③ 新机：导入证书
bash Tools/import_cert.sh

# ④ 新机：重新构建 + 启动，然后按引导授权
bash build.sh && open build/SwiftAltTab.app
```

**为什么不能只拷文件夹**：证书私钥在登录钥匙串里，不在项目文件夹里。
新机上没有它，`build.sh` 会回退 ad-hoc 签名，代码签名的「指定要求」从
`certificate leaf` 变成二进制的 cdhash，于是**每次重新构建都要重新授权**。
带上同一张证书，指定要求不变，授权一次就一直有效。

若只是想用、完全不打算再构建，也可以只拷文件夹直接双击 `build/SwiftAltTab.app`——
签名已嵌在 app 里，授权同样有效。但注意：本应用是自签名未公证的，
**经 AirDrop / 网盘 / U 盘传输后会被打上隔离属性**，双击会报「无法验证开发者」，
需要先解除：

```bash
xattr -dr com.apple.quarantine build/SwiftAltTab.app
```

换了 macOS 大版本后，建议先跑两条自检（本工具依赖两个私有 API）：

```bash
build/SwiftAltTab.app/Contents/MacOS/SwiftAltTab --identtest       # AX 身份语义
open build/SwiftAltTab.app --args --captest && cat ~/Library/Logs/SwiftAltTab/captest.txt   # 截图能力
```

前者报 ❌ 说明窗口模型的地基变了；后者若「CGSHWCapture 抓到内容: 0」
说明最小化窗口的预览失效（会自动退回应用图标占位，不会崩）。

MRU 顺序存在 UserDefaults 里，不随文件夹迁移，新机上用几次会重新积累。

## 退出

点击菜单栏图标 → 「退出 SwiftAltTab」。

## 目录结构

```
Sources/
  main.swift                入口（含 --list / --diagnose 调试模式）
  AppDelegate.swift         应用生命周期、菜单栏、权限引导
  Permissions.swift         辅助功能 / 屏幕录制权限查询与轮询
  OnboardingWindow.swift    权限引导窗口

  AXPrivate.swift           _AXUIElementGetWindow 私有 API + AXUIElement 便捷扩展
  AXWorker.swift            AX 专用线程（AXObserver 宿主）+ 并发枚举与超时控制
  AXWindow.swift            窗口实体、显示状态、过滤规则
  AppRecord.swift           单个应用的 AX 上下文 + AXObserver 订阅
  WindowStore.swift         MRU 唯一真相源、对账、精确激活
  MRUStore.swift            MRU 顺序的跨启动持久化
  SpaceProbe.swift          当前空间判定 + z-order；以及「跨 Space 还活着的窗口」查询

  HotkeyEngine.swift        输入层抽象、热键绑定、导航键映射
  EventTapHotkeyEngine.swift CGEventTap 主路径
  HotkeyManager.swift       Carbon 降级路径
  ModifierWatchdog.swift    免权限的「松开 Option」轮询兜底
  InputCoordinator.swift    主路径/降级路径的选择与热升级

  SwitcherUI.swift          面板、卡片、扁平网格
  SwitcherController.swift  状态机与面板构建
  WindowThumbnail.swift     缩略图缓存（线程安全 + TTL + LRU + 预热）
  CGSPrivate.swift          CGSHWCaptureWindowList 私有 API（抓最小化窗口）
  Diagnostics.swift         命令行诊断
  Log.swift                 文件日志与产物目录（~/Library/Logs/SwiftAltTab/）
  LaunchAtLogin.swift       开机自启（SMAppService）+ 安装位置判定
Tools/
  install.sh                安装到 /Applications（供所有用户）
  make_cert.sh              一次性创建自签名代码签名证书
  export_cert.sh            导出签名证书（迁移新机用）
  import_cert.sh            在新机导入签名证书
  make_icon.swift           图标绘制器
  make_icon.sh              一键生成 Resources/AppIcon.icns
build.sh                    一键构建（编译 + strip + 稳定签名）
Resources/
  Info.plist
  AppIcon.icns              应用图标（重新生成：bash Tools/make_icon.sh）
```

## 设计要点

**为什么用 AX 而不是 CGWindowList 枚举窗口**：`CGWindowListCopyWindowInfo` 只能按窗口层级和尺寸过滤，
实测会混入 Lightroom Classic 的 1920×70 工具条、QSpace Pro 的 100×128 小面板等一堆非真实窗口；
而且 `kCGWindowName` 需要屏幕录制权限，实测经常为空。AX 的 `subrole == AXStandardWindow`
才是区分「文档窗口」和「工具面板」的正确依据，AX 标题也只需辅助功能权限。

**为什么需要私有 API**：用到四个，都通过 `@_silgen_name` 直接绑定符号。

`_AXUIElementGetWindow` —— AX 世界（可精确操控窗口）和 CGWindow 世界（可截图、可判断所在空间）
需要一座桥，它是唯一的途径。本机实测覆盖率 100%。

`CGSHWCaptureWindowList` —— 抓取**最小化 / 其他空间**窗口的预览图。
本机实测（20 个窗口）：`CGWindowListCreateImage` 只抓到 8 个（全是当前可见的），
对最小化窗口一律返回 nil；而它抓到全部 20 个。换 ScreenCaptureKit 也解决不了这个问题，
SCK 同样抓不到最小化窗口。附带好处是它返回名义分辨率而非 Retina 分辨率，内存约省 4 倍。

后两个用来绕开 AX 的一个盲区：**`kAXWindows` 只返回当前 Space 上的窗口和最小化窗口**，
其他 Space（含全屏 Space）上的窗口被静默省略，返回的还是「成功、空列表」——
无法与「这个应用真的没有窗口」区分。

`_AXUIElementCreateWithRemoteToken` —— 用 pid + 元素 ID 直接构造 AX 元素，
从 0 暴力试探把 `kAXWindows` 不肯列的窗口找出来（AltTab 同款做法）。
实测 macOS 15.6 上原生 / Electron / JVM 应用都可用，2000 个 ID 约 0.03–0.09 秒。

`CGSCopySpacesForWindows` —— 查询窗口归属的 Space 列表。空数组 = 已 orderOut 的隐形窗口
（微信的隐藏窗、关掉的对话框），没有它，暴力枚举会把这些翻出来当成真窗口。

前两个有公开 API 的回退路径；后两个失效时「其他 Space 的窗口」会退化成只有访问过该 Space
才出现，都不会崩溃。升级 macOS 后用 `--identtest`、`--captest`、`--diagnose`（看输出里的
「补发现」是否仍能找到其他 Space 的窗口）复测这些假设。

**AX 调用必须设超时**：实测对无响应的应用发 AX 查询会阻塞调用线程超过 2 分钟。
所以每个应用元素创建时立刻 `AXUIElementSetMessagingTimeout(0.25)`，
枚举在专用线程并发进行，整轮还有 0.35 秒的硬超时兜底。

## 自定义图标

修改 `Tools/make_icon.swift` 中的绘制代码后运行 `bash Tools/make_icon.sh`，
再执行 `bash build.sh` 打包。

## 致谢

窗口枚举与跨 Space 补发现的思路参考了 [AltTab](https://github.com/lwouis/alt-tab-macos)。

## 许可

MIT，见 [LICENSE](LICENSE)。
