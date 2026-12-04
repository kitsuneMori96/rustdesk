# 排障手册（Windows 被控端 / 手机端）

这份文档不是功能说明，是「下次遇到问题怎么自己查」的手册。
里面每一条结论都是真机 + 日志 + 探针验出来的，不是推出来的。
功能与测试项在 `CHECKLIST.md`，构建步骤在 `ANDROID_BUILD_NOTES.md`，协作分工在 `COLLABORATION.md`。
历史案例复盘已移入 `TROUBLESHOOTING-ARCHIVE.md`，本文只留当前有效的排查方法与已知坑。

约定：文档里不写密码、Peer ID、公网 IP。

---

## 0. 四步法

任何「不好使了」的反馈，按这个顺序走，不要跳步：

1. 取证：先证明代码在跑、命令收到了、走到了哪一行。没有日志就先去埋日志，别猜。
2. 归因：把时间线上的所有症状排在一起看。多个症状经常是同一个原因。
3. 最小修复：只改导致现象的那一处。修完能解释全部症状才算找对了。
4. 复测：给出一条能证伪的验证（日志里应该出现哪一行、界面上应该看到什么）。

反例（这次真踩了）：用户报「自动解锁没行动」，我第一反应是逻辑不对，
实际上一半是判定误报、一半是那次根本不该成功（锁屏期间系统禁止改显示模式）。
如果先取证，两条日志就能定死。

---

## 1. 环境与日志地图

### 进程拓扑（这条决定日志在哪）

- `RustDesk.exe --service`：会话 0，SYSTEM。它负责拉起登录会话里的 server。
- `RustDesk.exe --server`：会话 1（当前登录用户），SYSTEM。**被控端功能代码跑在这里**，
  锁屏输入、显示模式、DPI 缩放都必须是这个进程才有权限。
- `RustDesk.exe --tray` / 前台 UI：会话 1，用户权限。
- 只有 `--server` 的日志进 `C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\log\server\`。
  你在 `%APPDATA%\RustDesk\log\` 里翻不到被控端行为是正常的，那里只有 UI 和 `cm`（剪贴板/文件）。

### 日志路径速查

- 被控端（服务）：`C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\log\server\RustDesk_rCURRENT.log`
- 桌面 UI：`%APPDATA%\RustDesk\log\RustDesk_rCURRENT.log`
- 剪贴板 / 文件传输：`%APPDATA%\RustDesk\log\cm\`

### 「部署生效」怎么判定（别信 cp 成功）

已加载的 DLL 可以直接改名替换（本机验证过），但老进程仍跑旧镜像。所以：

1. 覆盖：当前 DLL 改名成 `.old` → 拷新的进去 → 删 `.old`（不要直接 `cp` 覆盖，可能被占用失败）。
2. `Restart-Service rustdesk`，让 `--service` 重新拉起 `--server`。
3. 证据 = 新 `--server` 进程 + 它的日志起始时间在你拷贝之后。
   `Get-CimInstance Win32_Process -Filter "Name='RustDesk.exe'" | Select ProcessId,SessionId,CommandLine`
4. 只看到服务 Running 不够，`--service` 在会话 0，跑旧镜像的往往是会话 1 那个没换。

### 文件被占用

装过 UU远程 / 托盘常驻的 RustDesk.exe 会锁住 DLL；用 QQ 传过的 APK 也会锁住导致 `packageRelease` 失败。
查占用用 Restart Manager（`rstrtmgr`，`RmGetList`），别乱 `kill`，先问用户。

---

## 2. 通用套路

### 2.1 先证明「收到」，再证明「收到后做了什么」

命令通道两端各埋一行日志，行号 + 关键入参的**特征**（不要写明文）。
一条消息「没反应」，先分清是没收到、还是收到了被前面的分支拦掉。

### 2.2 把布尔判定拆成多状态

`is_lock_screen() -> bool` 出问题时你只能猜。改成带状态码 + 把判据本身打进日志：

    -1 打不开输入桌面
     0 输入桌面不是 Winlogon（顺带记桌面名）
     1 是 Winlogon 但桌面里没有 LogonUI 窗口（UAC 安全桌面 / 切换瞬间）
     2 真锁屏

日志里那句 `skipped, state 0 desktop "Default"` 直接把根因指到「桌面名对不上」，
而原来那句 `skipped, not at the lock screen` 只会把人引向「代码逻辑错了」。

### 2.3 别信直觉，用探针独立验证 API 语义

不确定 Win32 API 在你这个编译单元里到底是 A 版还是 W 版、返回什么编码？
写个十几行的 P/Invoke 探针（`pwsh.exe`，不要用 PowerShell 5.1）直接调一次，看返回值。
这次就是探针打出 `desktop=Default`，才确认 `GetUserObjectInformation` 走的是 A 版。

探针脚本放系统临时目录，用完删掉，别留进仓库。

### 2.4 时间线对齐

把所有症状的时间戳抄到一行一行对照，再和日志、和用户操作顺序对。
本次对齐后的结论：22:07:24–29 防窥 commit 连环失败 + 22:07:29 解锁判「未锁屏」+ 22:07:51 `Desktop switched`
→ 电脑当时**确实锁着**，所以防窥必然开不起来，而解锁判定是误报。
症状「我的隐私屏设置又被改成关闭了」其实是「那次开启从没成功」，不是设置被写坏。
这一步省掉了至少一轮错误修复。

### 2.5 重试要有前提：失败原因是否会自己消失

- 会消失（锁屏期间禁止改显示模式、驱动刚插还没 ACTIVE）→ 轮询等待 / 延后重试，重试期间不打扰用户（不弹框、不 toast）。
- 不会消失（版本不支持、没权限）→ 干净失败 + 明确提示，别做 machinery 硬撑。
- 重试链路里**不要重复非幂等的动作**。`plug_in_monitor` 有数量上限、重复插会弹错误框，
  所以客户端要记住「这次会话已经预插过了」。

### 2.6 新旧版本共存用能力位

手机端会连到旧主机（官方 DLL / 旧自编译 DLL）。任何新协议都必须：

- 主机在 `platform_additions` 里报能力位（例如 `uu_auto_unlock`）；
- 客户端先查能力位，缺就走旧路径（旧的一次性盲输），不能让旧主机收到看不懂的命令。

反例：`uu:unlock:` 复用防窥 `impl_key` 通道，旧主机收到会当成隐私模式实现键处理，行为不可预期。

### 2.7 版本号混搭会直接崩

原生层复用官方 1.5.3 的 `librustdesk.so`，Dart/Kotlin 必须基于 tag `1.5.3`。
master 的 Kotlin 调了 1.5.3 里没有的 JNI（`setInputServiceOpen` 等），混搭是 `UnsatisfiedLinkError` 闪退。
所以「升级上游」和「换原生层」必须一起做，不能只换一边。

---

## 3. Windows 侧已知坑（现象 / 根因 / 正确写法）

### 3.1 A/W 宏陷阱：没定义 UNICODE，A/W 后缀函数会走 A 版

- 现象：桌面名比较永远不相等；文本处理看起来「什么都没发生」。
- 根因：`src/platform/windows.cc` 这个编译单元没有定义 `UNICODE`，
  于是 `GetUserObjectInformation`、`GetTextMetrics` 这类不带显式后缀的调用解析到 **A 版**，
  返回 **ANSI**。既有代码本来就用 `char[] + strcmp`，不是随便写的。
- 错误写法：`WCHAR name[256]` + `_wcsicmp(name, L"Winlogon")` → 永远 false。
- 正确写法：`char name[256]` + `_stricmp(name, "Winlogon")`。
- 通用规则：改这个文件之前先看邻居代码用什么类型；要用 W 版就显式写 `...W`。

### 3.2 虚拟屏设备名的 NUL 填充

- 现象：明明只插一块屏，DisplayConfig 里查不到 / 匹配不上；缩放「设了没生效」。
- 根因：`DISPLAY_DEVICEW.DeviceName` 是 `[WCHAR; 32]`，剩下全是 NUL。直接拿整串去匹配必然失败。
- 正确写法：按第一个 NUL 截断，再喂给 DisplayConfig / `change_resolution`。

### 3.3 锁屏（Winlogon 安全桌面）

四条都踩过，合起来才解释得通「密码对，但报密码错」：

1. 输入注入必须先把当前线程切到输入桌面：`SwitchDesktop`（我们的封装 `try_change_desktop()`）。
   只给 Chr 路径切了、Seq 路径没切 → 密码落到用户桌面被丢弃。
2. 通道选择：锁屏密码框只认 **Seq** 通道（`sessionInputString`）；
   逐字符 `inputKey` 走 Chr 路径会被丢。
3. `ChangeDisplaySettingsEx` 在锁屏期间被拒绝：`ret: -1`，`GetLastError: 0`。
   所以防窥在锁屏下必然开不起来，别当成驱动/NUL 回归去修。
4. LogonUI 会吞掉第一击（用来收起锁屏浮层）。注入密码前先 tap 一个无文本效果的修饰键（VK_SHIFT）。
5. 锁屏 vs UAC 安全桌面：两者桌面名都是 Winlogon。
   靠 `EnumDesktopWindows` 里有没有 `LogonUI.exe` 的窗口区分
   （`QueryFullProcessImageNameW` 取文件名比对）。判错会把密码注进 UAC 提示框。

### 3.4 `CDS_RESET` 会点亮别人的残留屏

- 现象：调分辨率/缩放之后，Windows 设置里冒出一堆虚拟屏。
- 根因：`ChangeDisplaySettingsExW` 的 `CDS_RESET` 提交会把其它 IDD 驱动下
  「attached 但没有模式」的显示器一并激活（本机 UU/GameViewer 有 9 个、Amyuni 2 个）。
- 正确写法：提交后主动用 `CDS_UPDATEREGISTRY | CDS_NORESET` 把多余的活动屏禁掉。
  日志行 `Privacy mode disabled extra display ...` 就是这段在工作。
- 顺带：`EnumDisplayDevicesW` 第 2 个参数传设备名字符串指针 = 按该设备过滤，传 NULL 才是全枚举。

### 3.5 Amyuni usbmmidd 虚拟屏

- `plug_in_monitor` **非幂等**、有数量上限，超了返回「already plugged」并弹客户端消息框。
  重试链路必须记住已预插（我们的 `_privacyPreplugged`）。
- 插入后约 6 秒才 ACTIVE，服务端只等 5 秒会误判失败。客户端节奏：预插 → 4s 发 on → 12s 重试 → 20s 回滚。
- 残留 devnode 会卡死后续插屏：拔屏/重插交错后设备管理器可能出现 `ROOT\DISPLAY\000N`（`CM_PROB_FAILED_ADD`），
  此后每次 `turn_on_privacy` 都报 `No virtual displays`（驱动新建实例失败，5s 轮询等不到 ACTIVE）。
  定位：`Get-PnpDevice -InstanceId 'ROOT\DISPLAY\*'` 找 `Status=Error` 的 USB Mobile Monitor 项；
  处理：`pnputil /remove-device 'ROOT\DISPLAY\000N'`，再验证 plug in 能出显示器（临时 PowerShell 探针可直接
  调接口 GUID `{b5ffd75f-da40-4353-8ff8-b6daf6f1d8ca}` + IOCTL `2307084`，in=0x10 插、0x00 拔）。
- 临时插屏探针测完必须拔掉（0x00），否则虚拟显示器会留在桌面上变第二屏。
- 驱动只认注册表里列出的分辨率：`HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\WUDF\Services\usbmmIdd\Parameters\Monitors`
  的 `(Default)` 与 `0`–`9`（最多 10 个，字符串 `宽,高`），实例创建时读取。设其它尺寸
  `ChangeDisplaySettingsExW` 返回 `-2`（DISP_CHANGE_BADMODE，日志里附带的 1400 是残留 GetLastError，没意义），
  虚拟屏停在 1024×768。默认列表里没有 3:2（go 的 1800×1200 就不行）。修复：插屏前把目标尺寸写进
  0–9 的空位/复用槽（自编主机固定用 9 号槽，每次改写），拔插一次后 `EnumDisplaySettingsW` 即能看到新档。
- 插屏后驱动有 monitor 但适配器 `StateFlags=0`（不 ACTIVE）时，`EnumDisplayDevicesW` 拿不到它，
  RustDesk 判「No virtual displays」。这是 Windows 显示拓扑停在「仅内置屏幕」的持久状态所致
  （`ChangeDisplaySettingsEx` 对虚拟屏返回 -1，`SetDisplayConfig TOPOLOGY_EXTEND` 返回 87）。
  修复：执行一次 `DisplaySwitch.exe /extend`，再 `/internal` 复位；之后插屏会自动激活（探针复测 `flags=0x1`）。
  注意 `/extend` 需要有目标屏在场才生效，所以顺序是「先插虚拟屏 → /extend → 拔屏 → /internal」。


### 3.6 DPI 缩放

- 写注册表 `PerMonitorSettings` **无效**：系统缓存，要注销才生效（真机实测仍 100%）。
- 正确做法：DisplayConfig 的未公开设备信息类型 `-3`（GET_SOURCE_DPI_SCALE）/ `-4`（SET_SOURCE_DPI_SCALE），
  直接 `DisplayConfigGetDeviceInfo` / `DisplayConfigSetDeviceInfo`。
- GET 结构 `{header; minScaleRel; curScaleRel; maxScaleRel}`，SET 只需 `{header; scaleRel}`；
  缩放档位相对**推荐值** 25% 一档：推荐 = `100 - 25*minScaleRel`，当前 = 推荐 + `25*curScaleRel`。
  主屏 source 用 `QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS)` 枚举，按 `DISPLAYCONFIG_SOURCE_DEVICE_NAME`
  等于 `\\.\DISPLAY1` 匹配（见 `windows.cc` 的 `findPrimarySourceHeader` / `getDisplayScalePercent`）。
- 必须在**登录会话的 `--server` 进程**里调。会话 0 的服务进程查询返回 0 条路径（探针实测）。
- 改后的值要能回滚：`setDisplayScalePercent` 首次调用时记住用户原缩放，
  最后一个会话结束（`on_all_connections_closed`，含意外断开）调 `restore_display_scale()` 还原。
  不记原值就会出现「远控退出后主机缩放还停在 150%」。
- 用户可能手动改过缩放：系统仍是推荐值 → 套用存储值；用户改过 → 保留并写回状态。别覆盖用户选择。

### 3.7 音频

- 协议的 `disable-audio` 只停串流，不关电脑扬声器。
- 1.5.3 官方主机没有主机侧静音通道（KEY_MAP 无音量键、`VolumeMute` 在 Translate 模式被丢弃、媒体键是切换语义）。
  要真静音只能自编译主机里用 WASAPI `IAudioEndpointVolume::SetMute`（幂等）。
- 状态要落盘并在服务启动时重放（`uu-host-state.json`），否则重启电脑后静音丢失/残留。

### 3.8 自定义命令怎么发（官方 .so 不能加消息类型）

复用 `TogglePrivacyMode.impl_key`，内容以 `uu:` 前缀，在 `connection.rs::toggle_privacy_mode` 里拦截，
要求 `is_authed_remote_conn()`，拦截后**不要**真的切隐私模式。已有：
`uu:mute` / `uu:restore-audio` / `uu:display:WxH`（手机端虚拟屏 desired mode）/
`uu:scale:<pct>`（DisplayConfig 改主机 DPI 缩放，显示菜单「缩放」行用）/
`uu:unlock:<base64 密码>`。
载荷解码用 `crate::common::decode64`（这个 crate 没有可直接用的 base64 依赖）。

分辨率不在这个通道里：桌面端直接用现成的「分辨率」子菜单（`sessionChangeResolution`），
点「适应本地分辨率」即跟随主控端；非标准分辨率（如 1800×1200）物理屏不支持时会失败，
真要做到只能建虚拟显示器，不属于当前范围。

Windows 主机的隐私模式在桌面端只暴露「不启用 / 关闭屏幕」两项（`kPrivacyModeImplVirtualDisplay`）：
关闭屏幕走虚拟显示器 impl，隐藏前提是主机服务在跑（impl 列表里有该项才显示）。

### 3.9 敏感数据

- 密码只在内存里 `Vec<u16>`，用完 `fill(0)`；日志只记次数和长度，绝不记明文。
- 手机端密码存 Android Keystore（AES-GCM，alias `uu_auto_unlock_v1`），
  本地 option 只存 `{on, enc}`；旧版本存的明文首次加载时自动迁移。
- 文档/清单/提交信息里不写密码、Peer ID、公网 IP。

### 3.10 Windows 触摸注入（单指原生触摸）

- 单指拖动若用 `SetCursorPos` + `mouse_event(LEFTDOWN/MOVE)` 模拟，被控端表现为**按住左键拖动**
  （选中文本/拖窗口），不是触摸滚动。远控单指滑动必须发真正的触摸接触。
- 正确做法：`InitializeTouchInjection(2, TOUCH_FEEDBACK_NONE)` + `InjectTouchInput`，
  填 `POINTER_TOUCH_INFO`（`PT_TOUCH`、`TOUCH_MASK_CONTACTAREA|TOUCH_MASK_PRESSURE`、pressure 32000、
  contact 矩形 ±2px），系统会合成 `WM_POINTER`/`WM_GESTURE` → 应用原生滚动/惯性滚动。
- 时序：DOWN（`POINTER_FLAG_DOWN|INRANGE|INCONTACT`）→ 若干 UPDATE（`UPDATE|INRANGE|INCONTACT`，
  坐标是累计绝对坐标）→ UP（`POINTER_FLAG_UP`）。坐标要 clamp 在虚拟屏内，否则注入失败。
- 双指捏合前必须先把单指接触抬起（否则多点冲突、手势不识别）；捏合两指间距围绕锚点展开，
  模拟 `WM_GESTURE` 的放大语义，比 Ctrl+滚轮更接近系统触控板。
- **不要保留 Ctrl+滚轮作为回退**：注入成功与回退交替时，一次捏合会把被控端缩放两遍
  （原生手势 + App 的 Ctrl+wheel），表现为抖动/放大过头。现在 Windows 主机只走 `inject_touch_pinch`，
  失败就什么都不做。注入坐标 X/Y 都要 clamp 在虚拟屏内，触点矩形越界会让 InjectTouchInput 失败。
- 客户端侧（`remote_input.dart`）只对 Windows 主机的桌面端启用原生触摸 pan，
  发 `TouchEvent.pan_start/pan_update/pan_end`（`PointerEventToRust(kPointerEventKindTouch, ...)`）；
  主机 `input_service.rs::handle_pointer_` 收到后调 `inject_touch_contact(0/1/2, x, y)`。

---

## 4. 手机端（Flutter）常见坑

- 官方 `.so` 提供的 `bind.session*` 是上限：新交互只能在 Dart/Kotlin 侧做，别指望发新协议消息。
- `SessionID` 是 `UuidValue` 不是 int：写 `sid == 0` / `int sid` 直接编不过。
- 沉浸式全屏用 `MainActivity` 的 `WindowInsetsController` 原生隐藏系统栏；
  Flutter 的 `immersiveSticky` 在部分 ROM 上无效。
- 远控页常驻 `FLAG_ALT_FOCUSABLE_IM`，要弹系统输入法的窗口前用 `_withIme()` 放行；
  点画布外第一次点击只收键盘、不透传鼠标。
- 打开键盘面板时画布**不缩小**（旧的上移缩小方案被否），靠 `ensureCursorVisible()` 做最小平移保证光标可见。
- 效果类问题一定要实测再改：捏合被采样门控饿死、Overlay 缓存子树不重建这类，静态看代码看不出来。
- 菜单项 `onChanged` 里**先发命令再 `setState`**：`RdoMenuButton` 默认 `closeOnActivate=true`，
  点击后子菜单会关闭；若第一句 `setState` 落在已销毁的 State 上抛异常，后面的 `bind.session*` 就不执行——
  表现为「点了菜单毫无反应」，客户端和主机日志都干净（桌面端「缩放」行踩过这个坑）。
- 桌面工具栏菜单会被 5s 自动收起带走：`_debouncerHide` 到点把工具栏收成小把手，`MenuBar` 锚点被销毁，
  浮层菜单跟着消失。触屏不产生 hover 事件，计时器不知道用户在菜单里点选（鼠标用户把鼠标移开菜单也会踩到）。
  修复：`SubmenuButton` 的 `onOpen/onClose` 维护每会话打开菜单计数，计数 >0 时 `_debouncerHideProc`
  不收起并 1s 后重试；会话销毁时清掉计数。


---

## 5. 构建 / 打包 / 校验

### 命令与耗时基线

- 主机 DLL：`C:\Users\Administrator\AppData\Local\Temp\rd-build\build.bat`
  （vcvars64 → `cargo build --release --lib --features flutter,hwcodec`，写 `dll.log`，末尾打 `BUILD_EXIT=`）
  实测增量 3m46s–4m14s；开 hwcodec 首次整编约 12m49s，改源后增量约 3m30s-4m。工具链：Rust MSVC（`C:\Users\Administrator\.cargo\bin`，PATH 里没有）、
  MSVC 14.51 `D:\soft\BuildTools`、LLVM 20+ 取 libclang、vcpkg `D:\soft\vcpkg` + `res/vcpkg-win`，triplet `x64-windows-static`。
- **hwcodec 硬编解（2026-12-03）**：`--features flutter,hwcodec` 需要静态 ffmpeg。
  `res/vcpkg-win/vcpkg.json` 加 `ffmpeg`（features `amf`/`nvcodec`/`qsv`，qsv 走 overlay 端口 mfx-dispatch），
  用 `vcpkg install --triplet x64-windows-static --x-install-root=res/vcpkg-win/installed` 首装约 11 分钟；
  构建环境必须设 `VCPKG_ROOT=D:\Download\Code\RustDesk\res\vcpkg-win`、`VCPKG_DEFAULT_TRIPLET=x64-windows-static`、
  `LIBCLANG_PATH=D:\soft\SDK\llvm_admin\LLVM\bin`。hwcodec 的 build.rs 从
  `$VCPKG_ROOT/installed/x64-windows-static/{lib,include}` 取 `avcodec/avutil/avformat` 与 `libmfx`。
  产物 40,314,368 B（未开 hwcodec 时 36.2 MB；官方 41.4 MB）。运行期验证：服务日志 `HwCodecConfig { ram_encode: [h264_qsv, hevc_qsv], ram_decode: [h264@D3D11VA, hevc@D3D11VA] }`、
  `Check hwcodec config, exit code: 0`；手机会话 `usable ... h264=true, h265=true`、`encoder: H265`、
  `new encoder: HWRAM(... name: "hevc_qsv" ...)`。Optimus 笔记本（显示接核显）上不会出现 NVENC，属正常。

- APK：`build_apk.bat`（Flutter 3.24.5 + JDK17，写 `apk.log`），Gradle 约 145s。
  `flutter/android/gradle.properties` 必须 `org.gradle.jvmargs=-Xmx2048M`，
  否则 `:app:packageRelease` 在 `IncrementalSplitter` 抛 OOM（1G 时）。
- **Windows 客户端 DLL/EXE（2026-12-04）**：`flutter build windows --release`，产物在
  `flutter/build/windows/x64/runner/Release/`，CMake 安装步骤会从 `target/release/` 拷
  `librustdesk.dll`。**坑**：Flutter 3.24.5 的 `visual_studio.dart` 只认 VS 2019/2022，
  本机装的是 VS 2026（18.x），会退化成 `Visual Studio 16 2019` 生成器然后报
  「could not find any instance of Visual Studio」。已在本机 SDK 打补丁
  （`cmakeGenerator` 加 `18 => 'Visual Studio 18 2026'`），删掉
  `bin/cache/flutter_tools.snapshot` 让其重建即可；VS 自带 CMake 4.3 支持该生成器。

### 成功判据

- 构建后先看 `BUILD_EXIT=` / Gradle 的 `BUILD SUCCESSFUL`，再读产物大小和哈希；
  管道尾巴（`| tail`）会把失败掩盖掉。
- Git Bash 调 `build.bat` 用 `cmd //c build.bat`（MSYS 会把 `//c` 转成 `/c`）。
  **不要**加 `MSYS_NO_PATHCONV=1`：cmd 会收到字面 `//c`，只打版本 banner 就退出 0，什么都没编。
  判定是否真跑过，看 `dll.log` 的 **mtime**（不是内容），旧日志的 `Finished in ...` 会骗人。
- 报「已修好」之前，必须有：产物哈希 + 部署证据（新进程/新日志）+ 一条可证伪的复测项。

### 工件一致性

- 任何一次代码改动，DLL / APK / 主机分发 zip 三处都要重打，只换一边测不出来。
- 构建进行中如果又来了新反馈：**先停构建**，攒齐改动再一次性打包，别出过时的包。
- Git Bash 里没有 `zip`，用 `/c/Windows/System32/tar.exe -a -c -f 目标.zip 内容...`。
- 重打之后要**全文扫一遍旧数字**：清单和 README 里过时的哈希、字节数、提交号、时间点，
  一次清干净，别只改被点到的那一行。被取代的中间包删掉，不留两个「最新」。
- 临时目录用固定命名（`rd-build`、`rd-dist-NNNN`），删除只写字面路径，不用 `mktemp` / 命令替换。

---

## 6. 复测项怎么写（能证伪）

每项包含：动作 → 期望现象 → 期望日志行 → 状态。

    - T40 未锁屏时连接：主机跳过注入（日志 `skipped, state 0 desktop "Default"`），鼠标键盘正常 → ⬜

状态只允许：⬜ 待测 ｜ 🔄 进行中 ｜ ✅ 通过 ｜ ❌ 失败 ｜ ⏸ 阻塞 ｜ 🗑 废弃。
「静态检查过」不是通过；只有真机验证过才打 ✅。
失败时把日志原文抄进条目里（截图也行），别只写「不行」。
负面结论也要记：本次「不是 NUL 截断回归、不是虚拟屏驱动冲突、不是 hwcodec 缺失、不是 Defender 拦的」
都是花时间排除出来的，写下来能防止下次重走。

---


## 案例：锁屏切换瞬间防窥失败与失败提示（2026-11-22 12:50）

**现象**：12:34 包真机，重连自动恢复防窥时约 4s 弹「隐私模式操作失败，请稍后重试」；手动开也可能秒失败。

**主机日志证据**（`ServiceProfiles\LocalService\...\log\server\RustDesk_rCURRENT.log`，12:40 一轮）：
- 12:40:20 手机断开 → 12:40:23 主机 turn_off → 12:40:29 重连 → 12:40:30 `Displays changed` + `Desktop switched`。
- 12:40:31 `[uu-diag] turn_on_privacy`；`win_virtual_display.rs:240 Failed ChangeDisplaySettingsEx, the virtual display, ret: -1, last error: 0`，4 次重试全失败。
- 12:40:35 主机发 `PrvOnFailed`，手机弹 toast；同一时刻 `auto_unlock: lock screen detected, desktop "Winlogon"` → 机器当时确实处于/正在进入锁屏。

**根因**：
1. 锁屏切换有短暂窗口，`OpenInputDesktop` 仍可能读到 Default，`uu:lock-state` 回 0，客户端按「已解锁」立刻提交，随后 Windows 已切到 Winlogon，提交被拒。
2. 客户端把主机的 `PrvOnFailed` 直接映射成 toast，没有回看锁屏态；于是「锁屏期间」的表现仍是失败 + 开关翻回。

**修法（纯 Dart）**：
- `lock-state==0` 不立刻提交：600ms 后重置状态并再探一次，两次都是 0 才 `_commitPrivacyOn()`。
- 主机隐私失败不再直接 toast：`model.dart` 在 chrome 挂载时转给 `uuState.reportHostPrivacyFailure`，chrome 复探锁屏态——非 0 回到「等待被控端解锁」，连续 3 次主机失败才取消并提示；auto 模式静默。
- 有 `uu_host_control` 能力的主机探测无回复时**不再盲目提交**（取消并提示「无法确认电脑是否已解锁」），只有旧主机才回退旧流程。

**教训**：对「正在变化」的资源（锁屏切换、显示拓扑变更）不能用一次瞬时采样做决定；失败通知先归因（查当前状态）再决定是否展示给用户。

---

## 案例：重连自动重发防窥绕过门控 + 自动解锁耗时分布（2026-11-22 14:15）

**现象**：14:07 锁屏重连仍弹「隐私模式操作失败，请稍后重试」，3.4s 后电脑自动解锁成功却不再重试；14:13 换修复包后同场景正常。

**根因（手机探针 + 主机日志对齐）**：
- 官方 `librustdesk.so` 在每会话**首帧**调用 `send_toggle_privacy_mode_msg`（`src/client/io_loop.rs:1503`），按它自己持久化的 `config.privacy_mode=true` 直接向主机发 `turn_on`，**完全绕过 Dart 的 `lock?` 门控**。
- 锁屏下主机 4 次 `ChangeDisplaySettingsEx` 全拒（14:07:23.6→25.76），27.75 回 `PrvOnFailed`；客户端状态被清空 → toast；主机 27.75 起自动解锁、31.17 成功，但客户端重试链已死。
- 次生 bug：新 chrome 先 `initState`、旧实例后 `dispose`，旧 dispose 把 `privacyChromeMounted=false`，导致失败直接 toast。

**修法（纯 Dart，commit a90abdbb5）**：
- 官方防窥报错一律不展示，只转发给状态机。
- 失败且意图仍为开（含 .so 自动重发失败）：静默置 pending 并重新 `lock?` 探测，锁屏则等解锁后自动重提。
- 空状态回显不再清 pending ON；chrome 挂载改计数。
- 终态仅手动模式提示「防窥未能开启，请解锁电脑后再试」。

**自动解锁耗时分布**（`grep auto_unlock.rs`，2026-11-22 共 11 次成功，全部 attempt1 失败、attempt2 成功 10/11）：
- 检测→成功：p50 3.76s，均值 4.04s，min 3.24s，p90≈6.0s，max 6.82s。
- 阶段：检测→attempt1 0.42–0.44s；attempt1 空等 2.06–2.09s（100% 浪费）；退格/间隔 0.62–0.66s；attempt2 注入→确认 0.12–1.85s（120ms 轮询）。
- 端到端（14:13 正常例）：首次解锁请求 18.455 → 主机成功 23.46 → 客户端 23.68；随后固定预插 4s → 27.68 请求 → 28.66 生效。首帧到生效约 12s。

**优化计划（待办）**：
1. 主机 auto_unlock：修 attempt1（开屏后点击密码框/延到 500ms/补发 Enter），预期解锁 5s → 1–1.5s。
2. 主机 turn_on_privacy：先查 `lock_screen_state()==2` 直接快速失败，省掉 4.1s 注定失败的重试（影响 .so 自动重发路径）。
3. 客户端：预插虚拟屏由固定 4s 改为轮询 `RustDeskVirtualDisplays`（~1–1.5s 即提交，保底 4s）；restore 起始 3s 改为 `pi.isSet` 事件驱动。
4. 验证：锁屏重连场景 ≥10 次，p50 ≤6s、无 toast，再定稿。

---

---

## 案例：预插轮询只认 RustDesk 虚拟屏，Amyuni 主机固定等满 4s（2026-11-22 14:40）

**现象**：14:37 锁屏重连轮，客户端日志 `commit ON ... vd=0` → `preplug ready=false after 4000ms`；主机 14:37:22.9 已发出解锁成功，却拖到 26.9 才提交 turn_on，27.65 防窥生效。

**根因**：预插轮询只看 `pi.RustDeskVirtualDisplays`（RustDesk IDD 列表），但本机被控端用的是 Amyuni usbmmidd，其活动屏数量在另一个平台字段 `pi.amyuniVirtualDisplayCount`（`src/virtual_display_manager.rs:64` 仅在计数 >0 时上报；显示拓扑变化时 `display_service.rs:643` 随 PeerInfo 下发）。主机日志同一轮 `disabled extra display \.\DISPLAY20/21` 证明 Amyuni 屏其实存在，客户端只是没看那个字段。

**修法（纯 Dart，uu_chrome.dart `_commitPrivacyOn`）**：
- `hadVirtualDisplay` 与轮询判据都改成 `RustDeskVirtualDisplays.isNotEmpty || amyuniVirtualDisplayCount > 0`；有屏就直接提交，不再重复预插、不再空等 4s（预计每轮省 2–3s）。
- 诊断行加 `isAmyuni=` / `amyuni=<count>`，便于下次一眼定位。

**教训**：平台能力有两个来源字段时，判据要同时覆盖；`vd=0` 不等于没有虚拟屏。

**同轮验证到的其他结论（14:36–14:37 两轮）**：
- 主机 fast-fail 生效：锁屏时 turn_on 17.814 → 17.817 即回 PrvOnFailed（3ms，原为 4.1s）。
- revert 后的 auto_unlock 正常：attempt2 成功 181ms / 1609ms，无「密码不正确」。
- attempt1 补发 Enter 的实验**不安全**（14:29 两轮 3/3 全失败，空密码被提交成错误密码），已回退，不再尝试同类改法。

**14:55 验证结果（APK `ec2ac984`）**：
- 手动开（未锁屏）：37.36 点开关 → 37.97 两次 0 确认 → commit 时 `amyuni=3 hadVD=true` 直接提交 → 38.93 生效，约 1.6s；不再有 `preplug ready=false after 4000ms`。
- 锁屏重连（auto）：56.74 转发失败 → 56.76 探到 `lock-state:2` → 56.79 发解锁 → 02.49 解锁成功（attempt3 仅 135ms，attempt1/2 未离屏）→ 02.70 立即提交 → 04.08 防窥生效。首帧到生效 7.3s，比上一轮 9.8s 少约 2.5s。
- 注意：本次 `injected 1/1 characters`，密码长度就是 1 位；attempt1 被锁屏首击吞掉属预期，attempt2 偶发未离屏，仍由 attempt3 兜底。

---

## 案例：自编译 DLL 导致桌面端常亮「版本较低，点击升级」（2026-11-22 15:03）

**现象**：Windows 客户端首页左侧常驻粉色卡片「状态 / 你安装的版本比当前运行的低 / 点击这里升级」。

**根因**：
- 卡片由 `desktop_home_page.dart:469` 的 `bind.mainIsInstalledLowerVersion()` 驱动，DLL 侧 `ui_interface.rs is_installed_lower_version()` 比较编译期 `BUILD_DATE` 与安装器写入注册表的 `BuildDate`。安装目录仍是官方 1.5.3 安装器，自编译 DLL 的 BUILD_DATE 恒更新 → 永远为真。
- 另一条 `do_check_software_update()` 会请求 rustdesk.com 版本接口，卡片按钮指向上游 release；其 auto-updater 还可能把官方 DLL 覆盖回来。

**修法（DLL `F42E1A9D`）**：
- `is_installed_lower_version()` 恒返回 false（自编译包不参与安装态比较）。
- `do_check_software_update()` 直接返回 Ok，不再写 `SOFTWARE_UPDATE_URL`（不再出现「发现新版本」卡，也不会自动更新覆盖）。

**验证**：15:03 部署后服务重启，新 `--server` 正常拉起、无 panic；客户端首页不再出现该卡。

**教训**：替换官方 DLL 的自编译发行版，所有「安装态/更新态」判断（BUILD_DATE、版本接口、auto-update）都要单独审一遍，否则会给用户一个通往上游的陷阱按钮。

**首个发行**：GitHub release `v1.5.3-uu.1`（fork，APK `ec2ac984…` + 主机包 `407CA12E…` 双资产），发行说明含安装步骤与 SHA256。

---

## 案例：安卓启动更新检查改接 fork release（2026-11-22 15:15）

**背景**：安卓端复用官方 1.5.3 `librustdesk.so`，其 `do_check_software_update()` 无法修改：启动时会请求 api.rustdesk.com，把「下载新版本」横幅指向 rustdesk.com；桌面端则因自编译 DLL 禁检而永不提示。两端口径需统一到 fork release。

**做法（纯 Dart，APK）**：
- `common.dart checkUpdate()`：仅 Android 生效；启动时 `mainSetLocalOption(enable-check-update=N)` 关掉官方检查；1s 后拉 `https://api.github.com/repos/kitsuneMori96/rustdesk/releases/latest`，解析 `tag_name`/`html_url`。
- 版本比较：标签需匹配 `vX.Y.Z-uu.N`，仅当 N 大于内置 `kUuCurrentReleaseTag` 的 N 才把 URL 写入 `stateGlobal.updateUrl`（横幅出现）；不匹配/网络失败一律静默。
- `connection_page.dart _buildUpdateUI`：不再硬编码 rustdesk.com，直接打开传入 URL，并在按钮文字后附版本标签。
- 新版本发布后必须同步把 `consts.dart: kUuCurrentReleaseTag` 改成新标签再打包，否则客户端会重复提示。

**验证**：logcat 启动后应出现 `[uu-diag] fork latest release: v1.5.3-uu.1 (current v1.5.3-uu.1)`；同标签不出现横幅；把常量改小做临时包可验证横幅与跳转。

**回归与修复（16:04）**：首版接线包（`e23c6774`）把整个连接页渲染成灰块。原因：`_buildUpdateUI` 先算 `Uri.parse(url).pathSegments.last` 再判断 `url.isEmpty`，空 URL 时 `last` 在空列表上抛 StateError，Obx 子树整体构建失败（release 下表现为灰色占位）。修法：空 URL 首行直接返回占位，标签解析改为空列表保护。`fad350dd` 已装机：首页正常、logcat 仍打印 fork latest release 行。

---

## 案例：被控端整机鼠标卡顿（虚拟屏重放 → 采集重启 → 掉 GDI）（2026-11-24 19:44）

**现象**：手机通过 uu 客户端连上 Windows 被控端后，主机**整机**鼠标明显卡顿（不只是远控画面内）；同一台机器时好时坏。

**判别（服务日志）**：读 `C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\log\server\RustDesk_rCURRENT.log`（普通权限打不开，提权复制一份），按关键词过滤：

- `#displays=` 从 1 跳到 3–4；
- `Displays changed` 后紧跟采集器 `SWITCH`；
- 数秒后出现 `No image, fall back to gdi`，之后持续 GDI 采集 2560×1600。

前两条出现即说明拓扑被虚拟屏打乱；第三条决定卡不卡——有 SWITCH 但没掉 GDI 时不卡。

**根因链**：

1. 手机端把工具栏「虚拟屏 +」的结果持久化在会话选项 `virtual-display` 里；
2. 客户端 `send_toggle_virtual_display_msg`（`src/client/io_loop.rs`）在收到首帧后按该选项逐条重放 `ToggleVirtualDisplay{on:true}`；
3. 主机 `toggle_virtual_display` → `virtual_display_manager::plug_in_monitor` 每请求一次插一块 Amyuni 虚拟屏（上限 4）；
4. 拓扑 1→4 触发视频服务 SWITCH、重建采集器；新 DXGI 采集器在 `DXGI_RECOVERY_FRAME_GRACE`（2 秒）宽限期内拿不到帧，永久退回 GDI；
5. GDI 2560×1600@30fps 软拷贝吃满主机，表现为整机鼠标卡。

**规避（已实测有效）**：在**保持连接**的状态下，把手机端虚拟屏计数减到 0（或点「全部拔出」），**确认计数为 0 后再断开重连**。断开状态下操作无效，重连会重放旧条目。按此法重连后日志全程 `#displays=1`，0 次 SWITCH、0 次 `access lost`、0 次 `fall back to gdi`，鼠标第一秒起就流畅。

**易误判**：开关防窥会经 DisplayConfig 顺手清掉多余虚拟屏，于是出现「开一下/关一下防窥鼠标就好了」的假象——好的原因是虚拟屏被清了，不是防窥修好了采集。

**代码出处**：上述重放、采集重启、GDI 回退在 rustdesk/rustdesk `1.5.3` 中同样存在；本 fork 改动前提交的 `src/client/io_loop.rs` 与 `src/server/video_service.rs` 与上游逐字节一致（0 行差异），不是本 fork 引入的。

**未走代码层修复的原因**：

- 客户端不重放 `virtual-display`：改动小，但会改掉 uu 的「恢复上次虚拟屏」交互，属于产品决策；
- 采集侧（拓扑变化不重建 / 新采集器失败时保留旧采集器 / GDI 换 WGC）：能治根，但要动采集生命周期，跨平台跨显卡，单机复现不足以支撑，维护者无法复现时不宜提交；
- 试过的「宽限期加长」不是真修复（只降低概率），已撤回。


---

## 案例：手机输入法成对符号输入错乱（2026-12-03）

**现象**：手机上用输入法打自动补全的成对符号（`()`、`“”`、`（）`、`【】` 等），之后继续打字，被控端收到的是闭合符号串（如 `(a)` 变成 `())`）；更严重时输入彻底无法进行。后续一轮反馈为「输入永远落在成对符号内，用方向键也移不出去」。

**根因（两层）**：

1. 客户端 `remote_page.dart _handleNonIOSSoftKeyboardInput` 只比较新旧字符串**长度**，把增量当尾部新增。IME 自动补对时隐藏 `TextFormField` 的值是 `()`，光标停在中间；再打 `a`，新值 `(a)` 只长 1，代码取 `substring(旧长度)` 得到尾部 `)`，于是把闭合符号当新字符发出去。
2. 隐藏输入框是按键代理，不是真正的文档：手机侧插入点停在 `()` 中间，程序化回放用 `VK_RIGHT` 把主机光标也拉回括号内，于是下一次输入又落在括号里，用户在远端怎么移动光标都无效。

**正确写法（两处，缺一不可）**：

1. **按位置求差**：公共前缀/后缀求 `removed`/`inserted`；未变的后缀先 `VK_LEFT` 越过 → `VK_BACK` 只删改动段（按 rune 计字符，emoji 不能按 UTF-16 单元数退格）→ 插入新内容 → `VK_RIGHT` 回位。假设主机光标在已发送文本末尾。
2. **提交后收回插入点**：非组词态（`_textController.value.composing` 无效）把本地 `TextEditingValue.selection` 折叠到文本末尾。这样之后的输入都是尾部追加，落在被控端当前光标处；拼音组词中不调整，否则会打断候选。

**易误判**：删掉「成对符号特殊分支」里的 `_openKeyboardUnlocked()`（会重置输入框并重开键盘）后，输入仍偶发错乱时，不要先去查主机键盘布局/IME——问题在客户端文本 diff 与插入点，`input_service.rs` 的注入路径无需改。

**代码出处**：`flutter/lib/mobile/pages/remote_page.dart`，提交 `7e70f54f9`（位置差）与 `d71741edb`（插入点收回末尾）。

**验证**：真机（MEIZU 18 + 系统输入法）打 `（abc）` 后继续输入落在 `）` 后、远端方向键移动后输入落在光标处、拼音候选与连续退格正常，用户确认「正常了」。⚠ 该 APK 因测试签名重建（`%TEMP%` keystore 被清）需要先卸载旧版再安装，见 `ANDROID_BUILD_NOTES.md` §3.6。
