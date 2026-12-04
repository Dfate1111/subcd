//
//  SubCDApp.swift
//  App — 主界面：启动录屏广播、开关画中画、校准五通道融合参数
//

import SwiftUI
import Combine
import ReplayKit

@main
struct SubCDApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

// MARK: - 启动系统广播的按钮

/// RPSystemBroadcastPickerView 是唯一能弹「开始直播」系统面板的公开控件。
/// 点它 → 选 「SubCD Broadcast」→ 点「开始直播」，游戏的屏幕帧就流进 Extension。
struct BroadcastPicker: UIViewRepresentable {

    let extensionID: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let view = RPSystemBroadcastPickerView(
            frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        view.preferredExtension = extensionID
        view.showsMicrophoneButton = false
        view.tintColor = .systemPink
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

// MARK: - 主界面

/// 主 App 侧的最新配置，给 BusBridge 回推扩展用
enum ConfigRelay {
    static var current: CDConfig?
}

/// Darwin 通知 → SwiftUI 可观察状态。
/// 扩展每次推倒计时/指标，这里就 objectWillChange，body 自动重算。
final class BusBridge: ObservableObject {
    @Published var remaining: Double = 0
    @Published var metrics = SharedStore.Metrics()
    @Published var active = false
    /// 扩展是否在推数据（靠固定名字的心跳判断）
    @Published var connected = false
    /// 包里有没有 ReplayKit 扩展。没有就说明签名时扩展没打进去，
    /// 这时候无论怎么点「启动采集」都不会有数据。
    @Published var extensionPresent = false
    /// 有没有录好的替身音效模板
    @Published var hasTemplate: Bool = false
    /// 正在录模板
    @Published var capturing: Bool = false
    /// 自动学习攒了几个候选
    @Published var learnedSamples: Int = 0
    /// 自动学习成功次数（界面拿它来顺手打开模板开关）
    @Published var autoLearnedCount: Int = 0
    /// 正在做左右识别
    @Published var sideCalibrating: Bool = false
    /// 识别出来的「我方」在哪一侧：0 左 / 1 右 / -1 未知
    @Published var detectedMineSide: Int = -1
    /// 识别结果的说明文字
    @Published var sideCalibResult: String = ""

    private var lastAlive: Date?
    private var captureDeadline: Date?
    private var sideCalibDeadline: Date?

    init() {
        hasTemplate = SharedStore.hasTemplate()
        if let dir = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            extensionPresent = items.contains { $0.pathExtension == "appex" }
        }

        // 本端监听 appListen 给扩展连，本端发往扩展的 extListen。
        BusRoute.peerPort = BusRoute.extListen
        BusTCP.startServer(port: BusRoute.appListen) { line in
            guard let (kind, payload) = SharedBus.split(line: line) else { return }
            DispatchQueue.main.async { [weak self] in
                self?.handle(kind, payload)
            }
        }

        SharedBus.listen { [weak self] kind, payload in
            DispatchQueue.main.async { self?.handle(kind, payload) }
        }
    }

    /// Darwin 通知与本地 TCP 两条腿都汇到这里，谁先到就认谁。
    private func handle(_ kind: String, _ payload: String) {
        switch kind {
        case "remain":
            remaining = Double(payload) ?? 0
            markAlive()
        case "metrics":
            if let m = SharedBus.metrics(fromPayload: payload) {
                metrics = m
            }
            markAlive()
        case "active":
            active = payload == "1"
            if payload == "1" { markAlive() }
        case "alive":
            active = true
            markAlive()
        case "hello", "wantcfg":
            // 扩展起来了 / 在要配置：立刻把当前配置推过去。
            // 扩展往往比主 App 晚启动，不主动回推它就一直用默认参数。
            if let cfg = ConfigRelay.current {
                SharedBus.postConfig(cfg)
            }
        case "cfg":
            break
        case "captured":
            capturing = false
            hasTemplate = true
        case "autolearn":
            hasTemplate = true
            autoLearnedCount += 1
        case "learn":
            learnedSamples = Int(payload) ?? 0
        case "capturefail":
            capturing = false
        case "sidelisten":
            sideCalibrating = true
            sideCalibDeadline = Date().addingTimeInterval(13.0)
        case "side":
            sideCalibrating = false
            sideCalibDeadline = nil
            detectedMineSide = Int(payload) ?? -1
            sideCalibResult = (detectedMineSide == 0) ? "已识别：我方在左侧" : "已识别：我方在右侧"
        case "sidefail":
            sideCalibrating = false
            sideCalibDeadline = nil
            sideCalibResult = "没看到点数变化。请在对局中放一次替身再试，或直接手动选左右。"
        default:
            break
        }
    }

    /// 让扩展开一个 12 秒的对比窗口，这期间玩家放一次替身就能定出我方在哪侧。
    func startSideCalib() {
        sideCalibResult = "正在观察，请在对局里放一次替身…"
        sideCalibrating = true
        sideCalibDeadline = Date().addingTimeInterval(13.0)
        SharedBus.post("sidecalib")
    }

    /// 让扩展开录。4 秒后扩展自己收尾并存模板，然后推 "captured" 回来。
    func startCapture() {
        capturing = true
        captureDeadline = Date().addingTimeInterval(6.0)
        SharedBus.post("recstart")
    }

    func refreshTemplateFlag() {
        hasTemplate = SharedStore.hasTemplate()
    }

    private func markAlive() {
        connected = true
        lastAlive = Date()
    }

    /// 心跳超时判定（由界面定时器驱动）
    func tick() {
        if capturing, let d = captureDeadline, Date() > d {
            capturing = false
        }
        if sideCalibrating, let d = sideCalibDeadline, Date() > d {
            sideCalibrating = false
        }
        guard let lastAlive else {
            connected = false
            return
        }
        if Date().timeIntervalSince(lastAlive) > 2.0 {
            connected = false
            active = false
        }
    }

    /// 主动拉一次共享缓存。
    /// 只在 App Group 真正可用时才读——没有 group 权限时对方写的东西本进程
    /// 根本看不见，本地 UserDefaults 里那份是空的，读它只会把推送来的真值
    /// 覆盖成 0，读数每半秒闪一次。
    func pull() {
        guard SharedStore.groupAvailable else { return }
        remaining = SharedStore.readRemaining()
        metrics = SharedStore.readMetrics()
        active = SharedStore.isActive()
    }
}

struct ContentView: View {

    @StateObject private var pip = PiPHost()

    @State private var config = SharedStore.loadConfig()
    @StateObject private var bus = BusBridge()

    /// 三个读数都从 bus 取。bus 是 @StateObject，Darwin 推送一到就
    /// objectWillChange，body 自动重算——不需要再拿 @State 存副本，
    /// 存副本反而会慢半拍、还可能显示上一次的旧值。
    private var remaining: Double { bus.remaining }
    private var metrics: SharedStore.Metrics { bus.metrics }
    private var broadcastOn: Bool { bus.active }

    /// 采集状态的三态：扩展不在包里 / 扩展在但没启动 / 已连通
    private var statusText: String {
        if !bus.extensionPresent { return "扩展未安装" }
        if bus.connected { return "采集已连接" }
        return "未开始采集"
    }

    @State private var showVisual = false
    @State private var showFusion = false
    @State private var showAudio = false
    @State private var showChakra = false
    @State private var showTemplate = false

    private var extensionID: String {
        (Bundle.main.bundleIdentifier ?? "com.example.SubCD") + ".Broadcast"
    }

    /// 兜底轮询：Darwin 通知在极少数情况下会丢（进程被挂起、通知中心抖动），
    /// 0.5Hz 重读一次把状态拉回来，不至于一直卡在旧读数上。
    private let ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            Form {

                // ── 内联预览：PiP 的起点，必须真实可见一帧 ──
                Section {
                    ZStack {
                        PiPLayerView(pip: pip)
                            .frame(height: 110)
                        VStack(spacing: 2) {
                            Text(remaining > 0.001
                                 ? String(format: "%.1fs", remaining)
                                 : (bus.connected ? "READY" : "NO SIG"))
                                .font(.system(size: 40, weight: .heavy, design: .monospaced))
                                .foregroundStyle(remaining > 0.001 ? .red : (bus.connected ? .green : .gray))
                            Text(statusText)
                                .font(.caption2)
                                .foregroundStyle(bus.connected ? .green : .secondary)
                        }
                    }
                    // 帧计数：这块黑框里到底有没有在刷新，只有这个数字说了算。
                    // 数字不动 = 渲染器或保活出了问题；数字在涨而秒数不动 =
                    // 渲染正常，问题在数据链路。
                    HStack {
                        Text("画面刷新")
                        Spacer()
                        Text("帧 #\(pip.sentFrames)")
                            .monospacedDigit()
                            .foregroundStyle(pip.sentFrames > 0 ? Color.secondary : Color.red)
                    }
                    .font(.caption)
                } header: {
                    Text("预览")
                }

                // ── 第一步：屏幕采集 ──
                Section {
                    HStack(spacing: 14) {
                        BroadcastPicker(extensionID: extensionID)
                            .frame(width: 64, height: 64)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("点左侧圆形按钮").font(.subheadline.weight(.semibold))
                            Text("弹出面板后选择「SubCD Broadcast」→ 点「开始直播」")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // 诊断：把「扩展在不在」「连没连上」摊开说，不让人靠猜
                    Label {
                        Text(bus.connected ? "已连上采集扩展，开始检测" :
                             (bus.extensionPresent ? "点了上面的按钮，选 SubCD Broadcast 后要按「开始直播」"
                                                   : "扩展没进包：重签名时没勾选 PlugIns，或改了主 App 的 Bundle ID"))
                            .font(.caption)
                    } icon: {
                        Image(systemName: bus.connected ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    }
                    .foregroundStyle(bus.connected ? .green : .orange)
                } header: {
                    Text("1 · 启动屏幕采集")
                }

                // ── 第二步：画中画 ──
                Section {
                    Button {
                        pip.active ? pip.stopPiP() : pip.startPiP()
                    } label: {
                        Label(pip.active ? "关闭画中画" : "启动画中画",
                              systemImage: pip.active ? "pip.exit" : "pip.enter")
                    }
                    if let err = pip.lastError {
                        Text(err).font(.caption).foregroundStyle(.orange)
                    }
                } header: {
                    Text("2 · 悬浮倒计时")
                } footer: {
                    Text("画中画启动后直接切回游戏，倒计时会浮在游戏画面上。系统限制最多只有一个 PiP 窗口。")
                        .font(.caption2)
                }

                // ── 第三步：基础校准 ──
                Section {
                    HStack {
                        Text("替身 CD")
                        Spacer()
                        Text(String(format: "%.1f s", config.cdSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $config.cdSeconds, in: 8...30, step: 0.5)
                        .onChange(of: config.cdSeconds) { _, v in
                            SharedStore.saveConfig(config)
                            pip.setCD(v)
                        }

                    Stepper("确认帧数：\(config.framesToTrigger)",
                            value: Binding(
                                get: { config.framesToTrigger },
                                set: { config.framesToTrigger = $0; save() }),
                            in: 1...20)

                    Stepper("白亮连续帧数：\(config.whiteFrames)",
                            value: Binding(
                                get: { config.whiteFrames },
                                set: { config.whiteFrames = $0; save() }),
                            in: 1...15)

                    Stepper("锁定：\(String(format: "%.1f", config.lockSeconds)) s",
                            value: Binding(
                                get: { config.lockSeconds },
                                set: { config.lockSeconds = $0; save() }),
                            in: 0.2...3.0, step: 0.2)

                    Button("恢复默认", role: .destructive) {
                        config = CDConfig()
                        save()
                        pip.setCD(config.cdSeconds)
                    }
                } header: {
                    Text("3 · 基础校准")
                } footer: {
                    Text("替身 CD 用秒表实测：自己放替身，从按下到可再按下计时。带 CD 缩减的秘卷按实测值填。")
                        .font(.caption2)
                }

                // ── 视觉四路 ──
                Section {
                    DisclosureGroup("视觉阈值", isExpanded: $showVisual) {
                        sliderRow("白亮阈值", value: Binding(
                            get: { Double(config.whiteLevel) },
                            set: { config.whiteLevel = Int($0); save() }),
                            range: 150...250, step: 5, fmt: "%.0f")

                        sliderRow("白亮跃升下限", value: Binding(
                            get: { config.whiteRatioMin },
                            set: { config.whiteRatioMin = $0; save() }),
                            range: 0.02...0.40, step: 0.01, fmt: "%.2f")

                        sliderRow("帧差下限", value: Binding(
                            get: { config.meanDiffMin },
                            set: { config.meanDiffMin = $0; save() }),
                            range: 0.005...0.20, step: 0.005, fmt: "%.3f")

                        sliderRow("前景判定灰度差", value: Binding(
                            get: { Double(config.fgPixelThreshold) },
                            set: { config.fgPixelThreshold = Int($0); save() }),
                            range: 8...60, step: 1, fmt: "%.0f")

                        sliderRow("前景跃升下限", value: Binding(
                            get: { config.fgRatioMin },
                            set: { config.fgRatioMin = $0; save() }),
                            range: 0.05...0.70, step: 0.01, fmt: "%.2f")

                        sliderRow("质心位移下限", value: Binding(
                            get: { config.fgShiftMin },
                            set: { config.fgShiftMin = $0; save() }),
                            range: 0.05...0.80, step: 0.01, fmt: "%.2f")

                        roiEditor
                    }
                } header: {
                    Text("4 · 视觉通道")
                } footer: {
                    Text("四个下限都设成「刚好满分」：达到下限给 1.0 分，半门槛开始给分。白亮判特效、帧差判突变、前景判运动、位移判瞬移。")
                        .font(.caption2)
                }

                // ── 融合权重 ──
                Section {
                    DisclosureGroup("通道权重", isExpanded: $showFusion) {
                        sliderRow("白亮权重", value: Binding(
                            get: { config.wWhite }, set: { config.wWhite = $0; save() }),
                            range: 0...3, step: 0.1, fmt: "%.1f")
                        sliderRow("帧差权重", value: Binding(
                            get: { config.wDiff }, set: { config.wDiff = $0; save() }),
                            range: 0...2, step: 0.1, fmt: "%.1f")
                        sliderRow("前景权重", value: Binding(
                            get: { config.wFg }, set: { config.wFg = $0; save() }),
                            range: 0...2, step: 0.1, fmt: "%.1f")
                        sliderRow("位移权重", value: Binding(
                            get: { config.wShift }, set: { config.wShift = $0; save() }),
                            range: 0...2, step: 0.1, fmt: "%.1f")
                        sliderRow("音频权重", value: Binding(
                            get: { config.wAudio }, set: { config.wAudio = $0; save() }),
                            range: 0...2, step: 0.1, fmt: "%.1f")

                        Divider()

                        sliderRow("触发分数门槛", value: Binding(
                            get: { config.fireLevel }, set: { config.fireLevel = $0; save() }),
                            range: 0.5...5.0, step: 0.1, fmt: "%.1f")
                        sliderRow("单帧即触发门槛", value: Binding(
                            get: { config.instantLevel }, set: { config.instantLevel = $0; save() }),
                            range: 1.0...5.0, step: 0.1, fmt: "%.1f")
                        sliderRow("音频单独触发门槛", value: Binding(
                            get: { config.audioSoloLevel }, set: { config.audioSoloLevel = $0; save() }),
                            range: 0.5...3.0, step: 0.1, fmt: "%.1f")
                    }
                } header: {
                    Text("5 · 融合")
                } footer: {
                    Text("总分 = Σ(权重 × 通道置信度)，权重缺口由活通道按比例补回，所以音频断了不影响视觉。门槛 2.0 ≈ 两条通道满分。")
                        .font(.caption2)
                }

                // ── 音频通道 ──
                Section {
                    DisclosureGroup("音频", isExpanded: $showAudio) {
                        Toggle("启用音频通道", isOn: Binding(
                            get: { config.useAudio },
                            set: { config.useAudio = $0; save() }))

                        sliderRow("突增下限（dB）", value: Binding(
                            get: { config.audioSpikeDb },
                            set: { config.audioSpikeDb = $0; save() }),
                            range: 4...20, step: 0.5, fmt: "%.1f")

                        sliderRow("绝对响度下限（dBFS）", value: Binding(
                            get: { config.audioFloorDb },
                            set: { config.audioFloorDb = $0; save() }),
                            range: (-60.0)...(-20.0), step: 1, fmt: "%.0f")

                        sliderRow("中高频占比下限", value: Binding(
                            get: { config.audioBandRatioMin },
                            set: { config.audioBandRatioMin = $0; save() }),
                            range: 0.10...0.80, step: 0.01, fmt: "%.2f")

                        Toggle("音频可单独触发", isOn: Binding(
                            get: { config.audioSoloTrigger },
                            set: { config.audioSoloTrigger = $0; save() }))
                    }
                } header: {
                    Text("6 · 音频通道")
                } footer: {
                    Text("音频走 ReplayKit 的 .audioApp，不需要麦克风权限。单独触发适合雪地/白屏这类视觉失效的场地，代价是别人放大招也会计时。")
                        .font(.caption2)
                }

                // ── 奥义点通道（确定性信号，优先级最高） ──
                Section {
                    DisclosureGroup("奥义点", isExpanded: $showChakra) {
                        Toggle("启用奥义点通道", isOn: Binding(
                            get: { config.useChakra },
                            set: { config.useChakra = $0; save() }))

                        Text("左 \(pointsText(metrics.leftChakra))　·　右 \(pointsText(metrics.rightChakra))")
                            .font(.subheadline)
                            .foregroundColor(.secondary)

                        Text("正在计时：\(pointsText(metrics.chakra)) / \(config.chakraCount)")
                            .font(.subheadline)
                            .foregroundColor(metrics.chakra >= 0 ? .green : .orange)

                        HStack {
                            Text("我的游戏昵称")
                                .font(.subheadline)
                            Spacer()
                            TextField("例如 妖猫", text: Binding(
                                get: { config.myNickname },
                                set: { config.myNickname = $0; save() }))
                                .multilineTextAlignment(.trailing)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 150)
                        }

                        Text(sideHint)
                            .font(.caption)
                            .foregroundColor(metrics.mySide >= 0 ? .green : .secondary)

                        Picker("手动指定（识别失败时兜底）", selection: Binding(
                            get: { config.chakraSide },
                            set: { config.chakraSide = $0; save() })) {
                            Text("我在左").tag(1)
                            Text("我在右").tag(0)
                        }
                        .pickerStyle(.segmented)

                        sliderRow("第一点 X", value: Binding(
                            get: { config.chakraX },
                            set: { config.chakraX = $0; save() }),
                            range: 0...0.95, step: 0.0005, fmt: "%.4f")

                        sliderRow("对方第一点 X", value: Binding(
                            get: { config.chakraRightX },
                            set: { config.chakraRightX = $0; save() }),
                            range: 0...0.95, step: 0.0005, fmt: "%.4f")

                        sliderRow("点 Y", value: Binding(
                            get: { config.chakraY },
                            set: { config.chakraY = $0; save() }),
                            range: 0...0.30, step: 0.0005, fmt: "%.4f")

                        sliderRow("点间距 X", value: Binding(
                            get: { config.chakraStepX },
                            set: { config.chakraStepX = $0; save() }),
                            range: 0.005...0.040, step: 0.0002, fmt: "%.4f")

                        Stepper("一排几个点：\(config.chakraCount)", value: Binding(
                            get: { config.chakraCount },
                            set: { config.chakraCount = $0; save() }), in: 3...6)

                        sliderRow("亮度门槛（YUV）", value: Binding(
                            get: { Double(config.chakraLevel) },
                            set: { config.chakraLevel = Int($0); save() }),
                            range: 30...200, step: 5, fmt: "%.0f")
                    }
                } header: {
                    Text("7 · 奥义点通道")
                } footer: {
                    Text("判据照搬 PC 端同类工具：每颗点取一个 3×3 的中心，按 RGB 三条区间分成暗青（空）/ 亮蓝（普通点）/ 赤金（金点），非暗青的个数就是点数。YUV 画面没有 RGB，改用亮度 Y 判（暗青上界 60、亮蓝下界 89，门槛 70 最稳）。\n\n替身固定扣 1 点、奥义扣 4 点，所以「恰好少 1 点」几乎等于对面用了替身。读到点数时视觉四路一律不参与触发，所以血条滚动、图标转圈、回合横幅都不会再乱开表。\n\n默认点位按 1920×1080 基准换算：我方第一颗 0.107、对方第一颗 0.890、点间距 0.016、Y 0.102。读数应稳稳显示 4 / 4；对方放一次替身跳 3 / 4。一直 0 / 4 就把 X 和 Y 往正负 0.01 内微调，或把亮度门槛降到 55 试试。")
                        .font(.caption2)
                }

                // ── 音效模板（最像「替身」的一路） ──
                Section {
                    DisclosureGroup("替身音效识别", isExpanded: $showTemplate) {
                        Toggle("启用音效模板", isOn: Binding(
                            get: { config.useTemplate },
                            set: { config.useTemplate = $0; save() }))

                        HStack {
                            Text("模板：\(bus.hasTemplate ? "已录制" : "未录制")")
                                .font(.subheadline)
                                .foregroundColor(bus.hasTemplate ? .green : .orange)
                            Spacer()
                        }

                        HStack {
                            Text("自动学习")
                            Spacer()
                            Text(bus.learnedSamples > 0
                                 ? "攒了 \(bus.learnedSamples) / 3 段"
                                 : "等对局里的替身")
                                .font(.subheadline)
                                .foregroundColor(bus.learnedSamples > 0 ? .blue : .secondary)
                        }

                        HStack {
                            Text("当前相似度")
                            Spacer()
                            Text(String(format: "%.3f", metrics.templateScore))
                                .monospacedDigit()
                                .foregroundColor(metrics.templateScore >= config.templateMinScore
                                                 ? .red : .secondary)
                        }

                        sliderRow("相似度门槛", value: Binding(
                            get: { config.templateMinScore },
                            set: { config.templateMinScore = $0; save() }),
                            range: 0.60...0.98, step: 0.01, fmt: "%.2f")

                        Button(bus.capturing ? "正在录音…（对着麦克风无用，直接放替身）" : "录制替身音效") {
                            bus.startCapture()
                        }
                        .disabled(bus.capturing)

                        Button("清除模板", role: .destructive) {
                            SharedStore.clearTemplate()
                            bus.refreshTemplateFlag()
                        }
                    }
                } header: {
                    Text("8 · 音效模板")
                } footer: {
                    Text("不用录。开着采集打两三局，视觉那几路判定出替身时，程序会自动回看那 0.3 秒的音频，攒够 3 段相似的就把它们定成模板，然后自己把开关打开。相似度平时应在 0.4 以下，替身那一下会冲到 0.9 左右。手动录制那份留作兜底。")
                        .font(.caption2)
                }

                // ── 实时指标（调参时看这里） ──
                Section {
                    metricRow("白亮占比", value: String(format: "%.4f", metrics.white),
                              hot: false)
                    metricRow("帧差", value: String(format: "%.4f", metrics.diff),
                              hot: metrics.diff >= config.meanDiffMin)
                    // 白亮与前景现在比的是「相对基线的跃升」，原始值不再直接对标尺，
                    // 所以这两行不点亮，只在数值上给出绝对值供参考。
                    metricRow("前景占比", value: String(format: "%.3f", metrics.fgRatio),
                              hot: false)
                    metricRow("质心位移", value: String(format: "%.3f", metrics.fgShift),
                              hot: metrics.fgShift >= config.fgShiftMin)
                    // 两条诊断：亮度贴 0 = 拿到黑帧；格式不是 BGRA = 走了 CIImage 兜底。
                    // 单通道全零而画面其实在动，基本就是这两件事之一。
                    metricRow("画面亮度", value: String(format: "%.0f / 255", metrics.luma),
                              hot: metrics.luma < 20)
                    metricRow("帧格式", value: metrics.fmt == 0 ? "—" : fourCC(metrics.fmt),
                              hot: metrics.fmt != 0 && metrics.fmt != 0x42475241)
                    if metrics.white > 0.92 && metrics.diff < 0.002 {
                        metricRow("画面状态", value: "静态白屏，已忽略", hot: false)
                    }

                    metricRow("综合分数",
                              value: String(format: "%.2f / %.1f", metrics.score, config.fireLevel),
                              hot: metrics.score >= config.fireLevel)

                    metricRow("剩余", value: remaining > 0.001
                              ? String(format: "%.2f s", remaining) : "READY",
                              hot: remaining <= 0.001)

                    if config.useAudio {
                        metricRow("音频响度", value: String(format: "%.1f dB", metrics.audioDb),
                                  hot: metrics.audioSpike)
                        metricRow("中高频占比", value: String(format: "%.2f", metrics.bandRatio),
                                  hot: metrics.audioSpike)
                        metricRow("音频瞬态", value: metrics.audioSpike ? "命中" : "—",
                                  hot: metrics.audioSpike)
                        metricRow("音频通道", value: metrics.audioAlive ? "在线" : "无数据",
                                  hot: !metrics.audioAlive)
                    }

                    if !metrics.reason.isEmpty {
                        metricRow("奥义点", value: metrics.chakra >= 0 ? "\(metrics.chakra) / \(config.chakraCount)" : "未读到",
                              hot: metrics.chakra >= 0)
                    metricRow("左 / 右",
                              value: "\(pointsText(metrics.leftChakra)) / \(pointsText(metrics.rightChakra))",
                              hot: false)
                    metricRow("我在", value: metrics.mySide >= 0
                              ? (metrics.mySide == 0 ? "左" : "右")
                              : "待识别",
                              hot: metrics.mySide >= 0)
                    metricRow("上次触发", value: channelName(metrics.reason), hot: true)
                    }
                } header: {
                    Text("实时")
                } footer: {
                    Text("五路变红的越多越可信。综合分数过门槛且持续 N 帧就开表；过了「单帧即触发」门槛当帧就开表。音频通道显示「无数据」说明这条通道没在跑，权重已自动让给视觉。")
                        .font(.caption2)
                }
            }
            .navigationTitle("替身 CD")
            .onAppear {
                pip.setCD(config.cdSeconds)
                ConfigRelay.current = config
                // App 启动/回到前台时主动推一次配置：扩展可能已经跑起来了，
                // 不推的话它手里还是上一次（甚至默认）的参数。
                SharedBus.postConfig(config)
                bus.pull()
            }
            .onReceive(ticker) { _ in
                bus.pull()
                bus.tick()
                pip.setConnected(bus.connected)
                // 画中画不读任何共享缓存（没有 App Group 时那是空文件），
                // 只吃这里推过来的值，再由 PiPHost 用锚点法自己走秒。
                pip.setRemaining(bus.remaining)
                pip.setScore(bus.metrics.score)
                pip.setCD(config.cdSeconds)
            }
            .onChange(of: bus.autoLearnedCount) { _, _ in
                // 自动学会了就顺手把开关打开，省得用户再来点一次
                if !config.useTemplate {
                    config.useTemplate = true
                    save()
                }
            }
            .onChange(of: bus.detectedMineSide) { _, mine in
                // 识别出我方在哪侧，监视的自然是另一侧
                guard mine == 0 || mine == 1 else { return }
                config.chakraSide = (mine == 0) ? 1 : 0
                save()
            }
        }
    }

    // MARK: 写入

    private func pointsText(_ v: Int) -> String {
        v >= 0 ? "\(v)" : "?"
    }

    /// 阵营提示。识别结果是唯一可信来源，手动选择只当兜底。
    private var sideHint: String {
        if metrics.mySide >= 0 {
            let mine = metrics.mySide == 0 ? "左" : "右"
            let opp = metrics.mySide == 0 ? "右" : "左"
            return "已识别：你的昵称在\(mine)侧，正在计时\(opp)侧对手的点数"
        }
        if config.myNickname.trimmingCharacters(in: .whitespaces).isEmpty {
            return "填上昵称后自动判定你在哪一侧（血条旁会显示玩家名）"
        }
        return "等待识别昵称…进对局后每 3 秒试一次"
    }

    /// reason 在扩展里只记 ASCII 代号（要跨进程塞进通知名），这里翻成中文。
    /// 前缀 "!" 表示走的是「单帧即触发」路径，没有等帧数确认。
    private func channelName(_ code: String) -> String {
        let instant = code.hasPrefix("!")
        let body = instant ? String(code.dropFirst()) : code
        let names = ["W": "白亮", "D": "帧差", "F": "前景", "S": "位移", "A": "音频", "C": "奥义点", "T": "音效"]
        let n = names[body] ?? body
        return instant ? "\(n)（即时）" : n
    }

    /// 把 FourCC 数字化回可读的四个字符，例如 0x42475241 → "BGRA"。
    private func fourCC(_ v: Int) -> String {
        let bytes = [UInt8((v >> 24) & 0xFF),
                     UInt8((v >> 16) & 0xFF),
                     UInt8((v >> 8) & 0xFF),
                     UInt8(v & 0xFF)]
        let s = String(bytes: bytes, encoding: .ascii) ?? "????"
        return s.trimmingCharacters(in: .whitespaces)
    }

    private func save() {
        ConfigRelay.current = config
        SharedStore.saveConfig(config)
    }

    // MARK: 小组件

    private func sliderRow(_ title: String,
                           value: Binding<Double>,
                           range: ClosedRange<Double>,
                           step: Double,
                           fmt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(String(format: fmt, value.wrappedValue))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }

    private func metricRow(_ title: String, value: String, hot: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundStyle(hot ? .red : .secondary)
        }
    }

    // ROI 用归一化坐标调：0 = 左/上边缘，1 = 右/下边缘
    private var roiEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("检测区域 ROI（归一化）").font(.subheadline.weight(.semibold))
            sliderRow("X 起点", value: Binding(
                get: { config.roiX },
                set: { config.roiX = min($0, 0.8); save() }),
                range: 0...0.8, step: 0.01, fmt: "%.2f")
            sliderRow("Y 起点", value: Binding(
                get: { config.roiY },
                set: { config.roiY = min($0, 0.8); save() }),
                range: 0...0.8, step: 0.01, fmt: "%.2f")
            sliderRow("宽度", value: Binding(
                get: { config.roiW },
                set: { config.roiW = max(0.05, min($0, 1 - config.roiX)); save() }),
                range: 0.05...1.0, step: 0.01, fmt: "%.2f")
            sliderRow("高度", value: Binding(
                get: { config.roiH },
                set: { config.roiH = max(0.05, min($0, 1 - config.roiY)); save() }),
                range: 0.05...1.0, step: 0.01, fmt: "%.2f")
        }
    }
}
