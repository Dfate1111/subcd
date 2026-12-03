# SubCD — 火影忍者手游 · 对方替身 CD 悬浮计时器（iOS）

纯 iOS 原生、**免越狱**。五通道融合检测（白亮 / 帧差 / 前景 / 位移 / 音频）→ 加权投票 →
按 15 秒（可校准）倒计时 → **画中画**把倒计时浮在游戏画面上。

不注入进程、不读内存、不改包，唯一碰游戏的方式是「看屏幕 + 听声音」。

```
iPhone 屏幕 + 游戏音频
   │  ReplayKit（系统级，控制中心「开始直播」）
   ▼
Broadcast Extension
   ├─ 160×90 分析画布 → 白亮 / 帧差 / 前景占比 / 质心位移
   └─ 512 点 FFT     → dBFS 突增 / 中高频占比
        │  加权投票：score = Σ(权重 × 置信度)
        ▼
   SharedBus（Darwin 通知，payload 内嵌在通知名里）
        ▼
主 App（PiP 保活，后台 10fps 供帧）
   │  AVSampleBufferDisplayLayer + AVPictureInPictureController
   ▼
画中画浮窗：红色倒计时 / 绿色 READY
```

> 为什么不用 App Group：免费 Apple ID 不授予 App Groups capability，
> 带了该 entitlement 的 target 连签名都过不去。Darwin 通知不需要任何
> entitlement，是免证书场景下唯一可用的跨进程通道。代码里保留了探针检测，
> 有付费账号时把 `project.yml` 里的 entitlements 加回来就自动走 App Group。

---

## 1. 装到手机上

有三条路，按你手上有什么设备选。

### 路线 A：有 Mac（最省事，20 分钟）

| 项 | 要求 |
|---|---|
| macOS | 13+ |
| Xcode | 15+（App Store 下载） |
| 目标设备 | iOS 17.0+ **真机**（模拟器没有 ReplayKit 广播） |
| 工具 | XcodeGen：`brew install xcodegen` |
| 账号 | 任意 Apple ID，免费即可 |

```bash
cd SubCD
xcodegen generate
open SubCD.xcodeproj
```

Xcode 里改两处：

1. **Signing & Capabilities → Team**：`SubCD` 和 `Broadcast` 两个 target 都选你的 Personal Team，勾 Automatically manage signing。
2. **Bundle Identifier**：默认 `com.example.SubCD` 大概率撞车，换成 `com.你的拼音.SubCD`。改完必须同步改 **两处**（错一个 Extension 就不会出现在广播列表里）：
   - `project.yml` 里 `SubCD` 的 `PRODUCT_BUNDLE_IDENTIFIER`
   - `project.yml` 里 `Broadcast` 的 `PRODUCT_BUNDLE_IDENTIFIER`（必须是主 App 的 + `.Broadcast`）

然后：iPhone 用数据线连 Mac → Xcode 顶部选你的设备 → ⌘R。

装完在手机上要信任一次：**设置 → 通用 → VPN与设备管理 → 开发者 App → 你的 Apple ID → 信任**。
iOS 17+ 还要开 **设置 → 隐私与安全性 → 开发者模式** 并重启一次。

### 路线 B：只有 Windows（GitHub 云构建 + Sideloadly 侧载）

没有 Mac 也能装。用 GitHub 免费的 macOS runner 编译出一个**未签名 ipa**，再由 Windows 上的 Sideloadly 用你自己的 Apple ID 签名装进去。

**准备（Windows 一侧，一次装好）**

1. **iTunes**：从**微软商店**装（不要装 exe 版），Sideloadly 靠它的驱动连手机。
2. **iCloud for Windows**：同样从微软商店装。
3. **Sideloadly**：<https://sideloadly.io> 下载 `sideloadly_windows_setup.exe`，默认选项装完。

**第一步：把代码推上 GitHub**

```powershell
cd C:\Users\宋亚轩\Documents\deepseek-harness\default-workspace\SubCD
git init
git add .
git commit -m "subcd"
# 在 GitHub 网页上建一个 Private 仓库（名字随意，比如 subcd），然后：
git remote add origin https://github.com/你的用户名/subcd.git
git branch -M main
git push -u origin main
```

> 仓库要设成 **Private**。`.github/workflows/build.yml` 已经写好了，推上去就会跑。

**第二步：拿 ipa**

打开仓库页面 → **Actions** → 左侧 `build-ipa` → 右侧 **Run workflow** → 绿色按钮。
等 3~5 分钟，点进这次运行，页面底部 **Artifacts** 里下载 `SubCD-unsigned-ipa`，解压得到 `SubCD-unsigned.ipa`。

如果构建红了，看日志里第一个 `error:`。常见就两种：`xcodegen: command not found`（workflow 里 brew 装失败，重跑一次）或者签名相关（说明 `project.yml` 里 entitlements 没删干净）。

**第三步：侧载**

1. iPhone 用数据线连电脑，手机上点「信任此电脑」。
2. 打开 Sideloadly，`IPA` 处拖入 `SubCD-unsigned.ipa`。
3. `Apple ID` 填你的 Apple ID。**不要用主账号**，注册个小号更省心。
4. 点 **Start**，会弹两次框要 Apple ID 密码。开了两步验证的，去 <https://appleid.apple.com> → 安全 → App 专用密码，生成一个填进去（形如 `abcd-efgh-ijkl-mnop`）。
5. 进度条走完，手机上出现「替身CD」。

**第四步：信任 + 开发者模式**

- **设置 → 通用 → VPN与设备管理 → 开发者 App → 你的 Apple ID → 信任**
- **设置 → 隐私与安全性 → 开发者模式 → 打开**，重启手机

**第五步：7 天后重签**

免费账号签的 App 只有 **7 天**寿命，到点打开会闪退。重签不用重新编译：
Sideloadly 里再拖一次同一个 ipa（或它自动保留上次记录），Start，覆盖安装即可。数据不会丢。

### 路线 C：越狱设备

越狱机可以直接装自签 ipa，也可以用 TrollStore（iOS 14.0–16.6.1 部分版本）永久签名，不受 7 天限制。

---

## 2. 装不上的常见原因

| 现象 | 原因 | 处理 |
|---|---|---|
| Xcode 报 `Provisioning profile doesn't support the App Groups` | `project.yml` 里 entitlements 没删干净 | 搜 `application-groups`，全删 |
| 编译过了但装到手机报 `Unable to install` | Bundle ID 已被别人占用 | 换成 `com.你的拼音.subcd` |
| 广播列表里找不到 `SubCD Broadcast` | 两个 target 的 Bundle ID 前缀不一致，或扩展没嵌进去 | 扩展 ID 必须是主 App ID + `.Broadcast` |
| 装好点开闪退 | 没信任证书 / 没开开发者模式 | 见路线 B 第四步 |
| Sideloadly 卡在 `Generating...` | iTunes 不是微软商店版，驱动缺失 | 卸载重装商店版 iTunes |
| 用了 7 天后闪退 | 免费证书过期 | 重新侧载一遍 |

---

## 3. 生成并编译（命令行，给 CI 用）

```bash
xcodegen generate
xcodebuild -project SubCD.xcodeproj -scheme SubCD \
  -destination 'generic/platform=iOS' -configuration Release build
```

---

## 4. 使用流程

1. 打开 App，点「启动屏幕采集」的圆形按钮 → 系统弹出广播面板 → 选 **SubCD Broadcast** → **开始直播**。
   状态栏变红 = 采集已开始（视频帧 + 游戏音频都在流进来）。
2. 点「启动画中画」。Inline 预览里会先出现一个黑色小窗，随后转为 PiP 浮窗。
3. 直接切回游戏。PiP 窗会跟在你拖动的位置上，显示 `15.0 → 0.0`，归零变绿 `READY`。
4. 打完了：回到 App → 「关闭画中画」→ 控制中心停止直播。

> PiP 窗必须一直存在才能保活 Extension 的数据通道；把 PiP 划掉 App 会被挂起。

---

## 5. 五通道各自负责什么

任何单通道都会在某种场地失效，所以做了五条，各自出 0..1 的「置信度」再加权投票。

| 通道 | 观测量 | 抓什么 | 什么时候会失效 |
|---|---|---|---|
| 白亮 | ROI 内 R/G/B 全 ≥ `whiteLevel` 的像素占比 | 替身爆开的白烟 | 雪地/白墙/白屏整片高亮 → 常年偏高 |
| 帧差 | 与上一帧的平均灰度差 | 瞬发跳变（稳态高光不算） | 镜头推拉、UI 弹出动画同样跳变 |
| 前景 | 与慢速背景模型差 > 阈值的像素占比 | 运动能量，**与颜色无关** | 对方站着不动时几乎为 0 |
| 位移 | 前景质心在帧间的移动距离 | **人物瞬移到身后**——替身的本体行为 | 对方绕圈跑动也会位移 |
| 音频 | dBFS 突增 ∧ 够响 ∧ 中高频占比 | 替身那记「噗」的烟雾声 | 别人放大招/雷切也满足同样声学特征 |

融合：

```
每个通道先映射成 0..1：
    v = ramp(观测量, 门槛×0.5, 门槛)      // 门槛处给满分，半门槛开始给分
score = Σ (权重 × v)                     // 默认 1.0/1.0/0.8/1.0/1.2
score ≥ fireLevel(2.0) 连续 N 帧  →  开表
score ≥ instantLevel(2.9) 单帧    →  立即开表
```

关键设计：**死通道让出权重**。音频流 2 秒没来（`audioDeadAfter`）就判死，剩下的视觉四路
按比例归一化回满量纲——所以关掉音频不会让整套判据变迟钝，只是少一份证据。

默认 `fireLevel = 2.0` ≈ 任意两个通道满分。也就是「白亮够亮 + 帧差够大」这种经典双条件，
但允许 `白亮 0.9 + 帧差 0.6 + 前景 0.7` 这种弱信号组合也能凑够。

---

## 6. 校准（决定成败的一步，10 分钟）

默认参数是估计值，必须按你的设备分辨率 / 画质 / 机型微调。全程看 App 底部「实时」面板。

### 5.1 对齐 ROI

1. 进训练场，让对方（训练木偶也行）站到画面中央偏左，也就是实战里对方通常站的位置。
2. 把 `ROI X/Y/宽度/高度` 拖到大致圈住 **对方角色周身一圈**。
3. 判据：对方站着不动时，`白亮占比` 应稳定在 **0.005 以下**、`前景占比` 接近 **0**。
   若白亮常年 0.05+，说明 ROI 里有场地高光 / UI —— 缩小 ROI 或抬高「白亮阈值」。

### 5.2 读峰值，设下限

让对方连续放 10 次替身，肉眼扫一遍实时面板，记下每次 `白亮占比`、`帧差`、`前景占比`、
`质心位移` 的峰值。每个下限取 **第 2 低的峰值 × 0.7**。

四个下限都是「达到即满分」，所以别设成峰值——设成峰值的 70%，留出画质波动的余量。

### 5.3 看综合分数，而不是看单项

调完下限后，站立不动时 `综合分数` 应在 **0.5 以下**；放替身瞬间应到 **2.5 以上**。
如果站立时就在 1.5 上下，说明某个通道常年偏高，回 5.1 处理。

### 5.4 消抖

| 症状 | 调什么 |
|---|---|
| 没放替身也在倒数 | 抬 `白亮占比下限` / `帧差下限`；`确认帧数` → 3；`触发分数门槛` → 2.4 |
| 放了替身不倒数 | 四个下限各降 20%；`确认帧数` → 2；`ROI 宽度` +0.1 |
| 一次替身倒两次 | `锁定` → 1.5–2.0 秒 |
| 走位/普攻就触发 | 抬 `质心位移下限`（0.22 → 0.30）；抬 `前景占比下限` |
| 镜头一动就触发 | 抬 `帧差下限`，或把 `帧差权重` 降到 0.6 |

### 5.5 音频通道

1. 开局进训练场，看 `音频响度` 是否在 −40 ~ −15 dB 之间跳动。若常年 −120，说明这条通道
   没数据（游戏静音了 / 该机型没给 ReplayKit 音频流）——此时视觉四路照样工作。
2. 让对方放替身，看 `音频瞬态` 是否命中。命中太频繁 → 抬 `突增下限`（9 → 12 dB）；
   完全不命中 → 降 `突增下限`（9 → 6 dB）、降 `中高频占比下限`（0.35 → 0.25）。
3. 雪地/白屏图这类视觉失效场地，打开 `音频可单独触发`（`音频单独触发门槛` 默认 1.0，
   音频满分 1.2 能过）。代价：别人放雷切/螺旋丸也会计时。

### 5.6 校准 CD 本身

秒表实测：自己放替身，从按下到可再次按下计时。默认 15 秒是基础值；带 CD 缩减的
秘卷/忍具按实测值调。宁可填大 0.2 秒——宁可晚判「好了」，也不要早判然后被反打。

### 5.7 验证清单

- [ ] 对方不动：白亮 < 0.005、前景 ≈ 0、综合分数 < 0.5，倒计时不动
- [ ] 对方放替身：至少三项变红，综合分数 > 2.5，倒计时从设定值开始减
- [ ] 连续放 10 次：触发 10 次，误差 ≤ 1 次
- [ ] 放通灵/秘卷（白烟类）：若触发，抬 `帧差下限` 并把 `帧差权重` 降到 0.6
- [ ] 走位、普攻、受击：不触发
- [ ] 音频通道显示「在线」，`音频瞬态` 在放替身时命中
- [ ] 关掉音频通道：视觉四路仍能正常触发（权重归一化生效）
- [ ] 切后台 30 秒再回来：PiP 仍在跑

---

## 7. 参数表

### 基础

| 参数 | 默认 | 作用 |
|---|---|---|
| `cdSeconds` | 15.0 | 替身 CD 秒数，秒表实测 |
| `framesToTrigger` | 2 | 连续过线帧数 |
| `lockSeconds` | 1.0 | 触发后锁定，防重复计数 |

### 视觉四路

| 参数 | 默认 | 作用 |
|---|---|---|
| `whiteLevel` | 200 | RGB 全 ≥ 此值算白亮；画质偏暗降到 180 |
| `whiteRatioMin` | 0.06 | 白亮占比门槛 |
| `meanDiffMin` | 0.045 | 帧差门槛 |
| `fgPixelThreshold` | 22 | 与背景模型差多少算前景像素（8~60） |
| `fgRatioMin` | 0.10 | 前景占比门槛 |
| `fgShiftMin` | 0.22 | 质心位移门槛（归一化，0.22 ≈ 横跳 1/5 ROI 宽） |
| `roiX/Y/W/H` | 0.30/0.20/0.40/0.60 | 归一化检测区域 |

### 融合

| 参数 | 默认 | 作用 |
|---|---|---|
| `wWhite/wDiff/wFg/wShift/wAudio` | 1.0/1.0/0.8/1.0/1.2 | 通道权重 |
| `fireLevel` | 2.0 | 触发分数门槛（连续 N 帧） |
| `instantLevel` | 2.9 | 单帧即触发门槛 |
| `audioSoloLevel` | 1.0 | 音频单独触发时的门槛 |

### 音频

| 参数 | 默认 | 作用 |
|---|---|---|
| `useAudio` | true | 总开关 |
| `audioSpikeDb` | 9.0 | 相对基线突增多少 dB |
| `audioFloorDb` | −38.0 | 绝对响度下限（dBFS） |
| `audioBandRatioMin` | 0.35 | 中高频（300–6000Hz）能量占比下限 |
| `audioSoloTrigger` | false | 允许音频单独触发 |

分析画布固定 160×90（`CDMath.analysisWidth/Height`）。想更灵敏可抬到 240×135，CPU 仍无压力。

---

## 8. 故障排查：症状 → 调什么

| 现象 | 原因 | 处理 |
|---|---|---|
| 一直 READY，指数全 0 | 广播没启动，或 Darwin 通道没通 | 看状态栏是否变红；无 App Group 时状态完全靠 Darwin，若主 App 刚启动先等 0.5 秒等第一次推送 |
| 白亮占比恒定一个非零值 | ROI 里有静态高光或 UI | 缩小 ROI，或抬 `白亮阈值` 到 220 |
| 前景占比恒定高 | 背景模型还没建立（刚启动）或 ROI 里有动态 UI | 等 3 秒；把 UI 排除出 ROI |
| 质心位移长期 0.5+ | ROI 太小，前景像素少，质心抖动 | 放大 ROI；`前景判定灰度差` 抬到 30 |
| 综合分数够但不开表 | `确认帧数` 太大或还在锁定期 | 降 `确认帧数`；等 `锁定` 秒数过去 |
| 音频通道显示「无数据」 | 游戏静音 / 机型不给 `.audioApp` 流 | 开声音；关掉音频通道，视觉四路照常 |
| 音频瞬态一直命中 | `突增下限` 太低 | 抬到 12~14 dB，抬 `中高频占比下限` |

---

## 9. 已知坑

1. **Extension 不出现在广播列表**：Bundle ID 必须是 `主AppID + ".Broadcast"`，且
   `preferredExtension` 拼出来的值要和它逐字符一致（代码用
   `Bundle.main.bundleIdentifier + ".Broadcast"`，所以只要 target 的 Bundle ID 对就行）。
2. **主 App 读数是 0，但广播已经开了**：跨进程走的是 Darwin 通知，通知名里内嵌
   payload，所以接收端必须用 `name = NULL` 注册才能收到全部通知——改成按名字注册
   就只会在 payload 完全一致的那一条上收到。另外收发两侧都要
   `.deliverImmediately`，否则扩展后台没 runloop，通知会攒着不发。
3. **PiP 起不来**：`isPictureInPicturePossible` 为 false，通常是 inline 层还没出过帧。
   等 0.5 秒再点；仍失败就检查 `UIBackgroundModes` 是否包含 `audio`。
4. **PiP 5 秒后消失**：`AVSampleBufferDisplayLayer` 断帧会被回收。代码里 10fps 常推帧，
   别改成一帧只推一次。
5. **PiP 里有进度条/快进按钮**：`pictureInPictureControllerTimeRangeForPlayback` 必须返回
   无限时长（已实现），返回具体时长就会出控件。
6. **倒计时比实际慢**：帧差与位移判据需要「下一帧」才能确认，固定晚 1–2 帧（16–33ms），
   可忽略；若在意，把 `确认帧数` 设 1 并把门槛抬到 `instantLevel`。
7. **横屏/竖屏 ROI 错位**：ReplayKit 给的是设备方向帧，横屏时宽高互换。切横屏后 ROI 的
   X/Y 语义会变，需要按横屏画布重调一次（实战都是横屏，调横屏那次即可）。
8. **黑边/刘海区域**：ROI 不要放进安全区外，那边是纯黑，白亮占比恒 0 会拉低整体值。
9. **背景模型吃掉慢动作**：背景 EMA 速度约 1/48，人物站 2–3 秒会被吸收成背景（这是特性：
   站着不动不产生假前景）。若发现「站桩太久后对方突然动」漏检，把
   `SampleHandler.swift` 里 `let delta = (Int(gray) - bgv) / 48` 的 48 改成 96（更慢）。
10. **免费账号 7 天掉签**：用 AltStore / Sideloadly 自动续签，否则每周重装一次。
11. **PiP 只允许一个**：系统限制，别同时开别的视频 App 的画中画，后者会抢走。
12. **旧配置解码失败**：`CDConfig` 手写了 `init(from:)` 用 `decodeIfPresent ?? 默认值`，
    升级后旧 JSON 缺 key 也能读。别改回合成的 Codable，否则用户校准会整份丢失。

---

## 10. 还能怎么再稳一档

按性价比排序：

1. **多 ROI 分区**：分「对方本体区」「对方身后区」两块，任一满足即触发，避免被特效遮挡漏检。
2. **位移方向判据**：替身是「向后跳」，质心位移有稳定方向（远离镜头 / 向画面上方）。加一层
   方向一致性可以干掉「绕圈跑动」的误报。
3. **模板匹配**：把替身特效首帧截成 32×32 模板，用 `vImage` 做 NCC 匹配；比阈值法稳，
   代价是模板要按画质存多份。
4. **音频指纹**：替身音效的频谱包络比「中高频占比」更有辨识度，用 8 段 mel 值做欧氏距离，
   能把雷切/螺旋丸排除掉。
5. **网络层**：抓包定位替身释放的 RPC opcode，客户端直接用包时间戳算 CD，精度到帧。
   这条要解析协议，成本高一个量级，视觉方案够用就别碰。

---

## 11. 文件树

```
SubCD/
├── project.yml                     # XcodeGen 工程定义（无 entitlements / Info.plist）
├── README.md
├── .github/workflows/build.yml     # GitHub Actions：出未签名 ipa
├── Shared/
│   ├── CDConfig.swift              # CDMath / CDConfig / ChannelSignals / ChannelHealth
│   │                               # / SubstituteCDState（融合状态机）/ SharedStore
│   └── SharedBus.swift             # Darwin 通知总线（payload 内嵌在通知名里）
├── App/
│   ├── SubCDApp.swift              # @main + BusBridge + ContentView + BroadcastPicker
│   └── PiPHost.swift               # PiPFrameRenderer + PiPHost + 两个 delegate + PiPLayerView
└── Broadcast/
    ├── SampleHandler.swift         # FrameAnalyzer（四路视觉）+ SampleHandler（组装融合）
    └── AudioSpikeDetector.swift    # 512 点 FFT 瞬态检测
```

`Shared/` 同时编进两个 target，保证检测逻辑与通信协议只有一份。

---

## 12. 单测

`SubstituteCDState` 是纯逻辑，直接测：

```swift
func testTwoChannelsFire() {
    var s = SubstituteCDState(config: CDConfig(), fps: 60)
    let sig = ChannelSignals(whiteRatio: 0.10, meanDiff: 0.10)   // 两个通道满分 → 2.0
    XCTAssertEqual(s.update(sig), 0)                             // 第 1 帧只确认
    XCTAssertGreaterThan(s.update(sig), 14.9)                    // 第 2 帧开表
}

func testOneChannelAloneDoesNotFire() {
    var s = SubstituteCDState(config: CDConfig(), fps: 60)
    let sig = ChannelSignals(whiteRatio: 0.10)                    // 只有白亮满分 → 1.0
    for _ in 0..<5 { _ = s.update(sig) }
    XCTAssertEqual(s.triggerCount, 0)
}

/// 关键回归：音频死了，视觉两路必须还能凑够分（权重归一化）
func testDeadAudioStillFires() {
    var s = SubstituteCDState(config: CDConfig(), fps: 60)
    let sig = ChannelSignals(whiteRatio: 0.10, meanDiff: 0.10)
    let health = ChannelHealth(audio: false, video: true)
    _ = s.update(sig, health: health)
    XCTAssertGreaterThan(s.update(sig, health: health), 14.9)
}

func testLockPreventsDoubleCount() {
    var s = SubstituteCDState(config: CDConfig(), fps: 60)
    let sig = ChannelSignals(whiteRatio: 0.10, meanDiff: 0.10, fgRatio: 0.30, fgShift: 0.40)
    for _ in 0..<10 { _ = s.update(sig) }
    XCTAssertEqual(s.triggerCount, 1)                             // 锁定期内不重复计时
}

func testAudioSoloOffByDefault() {
    var s = SubstituteCDState(config: CDConfig(), fps: 60)
    let sig = ChannelSignals(audioDb: -10, bandRatio: 0.7, audioSpike: true)
    for _ in 0..<5 { _ = s.update(sig) }
    XCTAssertEqual(s.triggerCount, 0)                             // 1.2 < 2.0
}

func testAudioSoloWhenEnabled() {
    var cfg = CDConfig()
    cfg.audioSoloTrigger = true
    var s = SubstituteCDState(config: cfg, fps: 60)
    let sig = ChannelSignals(audioDb: -10, bandRatio: 0.7, audioSpike: true)
    _ = s.update(sig)
    XCTAssertGreaterThan(s.update(sig), 14.9)                     // 1.2 ≥ audioSoloLevel(1.0)
}
```
