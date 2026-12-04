//
//  SubCDApp.swift
//  替身 CD —— 主界面
//
//  只做两件事：把「对手那排奥义点」读出来，少 1 就开 15 秒表；
//  以及用画中画把倒计时浮在游戏上。
//

import SwiftUI
import Combine
import ReplayKit
import AVKit
import AVFoundation
import UIKit

// MARK: - 入口

@main
struct SubCDApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

// MARK: - 启动采集按钮

/// ReplayKit 的系统广播选择器。iOS 不允许直接以编程方式启动广播，
/// 必须让用户点这个原生控件。
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(
            frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        v.preferredExtension = Bundle.main.bundleIdentifier.map { $0 + ".Broadcast" }
        v.showsMicrophoneButton = false
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

// MARK: - 配置中转

/// 扩展可能比主 App 晚起来，那时 cfg 早就发过了。扩展用 "wantcfg" 反问时
/// 要有地方拿到当前配置，这里存一份。
enum ConfigRelay {
    static var current: CDConfig?
}

// MARK: - 总线桥

/// 把扩展推过来的东西搬到 SwiftUI 的状态上。
final class BusBridge: ObservableObject {

    @Published var remaining: Double = 0
    @Published var metrics = SharedStore.Metrics()
    @Published var connected: Bool = false
    @Published var active: Bool = false
    @Published var extensionPresent: Bool = false
    @Published var detectedMineSide: Int = -1

    private var lastAlive: Date?

    init() {
        if let plugins = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(
               at: plugins, includingPropertiesForKeys: nil) {
            extensionPresent = items.contains { $0.pathExtension == "appex" }
        }

        // 没有 App Group 时 Darwin 通知从扩展发出会被静默丢弃，
        // 本地回环 TCP 是唯一可靠的那条线，必须由两端各自开自己那口。
        BusRoute.peerPort = BusRoute.extListen
        BusTCP.startServer(port: BusRoute.appListen) { [weak self] line in
            guard let self, let parts = SharedBus.split(line: line) else { return }
            DispatchQueue.main.async { self.handle(parts.0, parts.1) }
        }

        SharedBus.listen { [weak self] kind, payload in
            guard let self else { return }
            DispatchQueue.main.async { self.handle(kind, payload) }
        }
    }

    private func handle(_ kind: String, _ payload: String) {
        switch kind {
        case "metrics":
            if let m = SharedBus.metrics(fromPayload: payload) {
                metrics = m
                if m.mySide >= 0 { detectedMineSide = m.mySide }
            }

        case "rem":
            remaining = Double(payload) ?? 0

        case "on":
            active = true
            markAlive()

        case "off":
            active = false
            connected = false

        case "alive":
            markAlive()

        case "side":
            detectedMineSide = Int(payload) ?? -1

        case "hello", "wantcfg":
            // 扩展起来了 / 反过来问配置
            markAlive()
            if let cfg = ConfigRelay.current {
                SharedBus.postConfig(cfg)
            }

        default:
            break
        }
    }

    private func markAlive() {
        connected = true
        lastAlive = Date()
    }

    /// 2 秒没心跳就当扩展掉了。定时器兜底，别让界面一直显示「已连接」。
    func tick() {
        if let t = lastAlive, Date().timeIntervalSince(t) > 2.0 {
            connected = false
            active = false
        }
        // 没连上就主动敲一下扩展的门。扩展收到会回 hello，链路自然接起来。
        if !connected {
            SharedBus.post("wantcfg")
        }
    }
}

// MARK: - 主界面

struct ContentView: View {

    @StateObject private var bus = BusBridge()
    @StateObject private var pip = PiPHost()
    @State private var config = SharedStore.loadConfig()
    @State private var showChakra = false
    @State private var showPicker = false
    @State private var sideHintFromOCR = ""

    private let ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationView {
            Form {
                previewSection
                captureSection
                pipSection
                basicSection
                chakraSection
                liveSection
            }
            .navigationTitle("替身 CD")
            .onAppear {
                ConfigRelay.current = config
                SharedBus.postConfig(config)
            }
            .onReceive(ticker) { _ in
                bus.tick()
                pip.setRemaining(bus.remaining)
                pip.setPoints(bus.metrics.chakra)
                pip.setChakra(left: bus.metrics.leftChakra,
                              right: bus.metrics.rightChakra,
                              opponentSide: config.chakraSide)
                pip.setConnected(bus.connected)
                pip.setCD(config.cdSeconds)
            }
            .onChange(of: bus.detectedMineSide) { _, mine in
                guard mine == 0 || mine == 1 else { return }
                // 以前这里直接改 config.chakraSide，等于让一个会认错的 OCR 决定读哪边。
                // 认错一次整场读数就是反的，还不报错，比读不出来危险得多。
                // 现在识别结果只做提示，实际监视侧永远以手动选择为准。
                sideHintFromOCR = (mine == 0) ? "识别到我方在左，对手在右" : "识别到我方在右，对手在左"
            }
            .sheet(isPresented: $showPicker) {
                PointPickerView(config: $config) {
                    save()
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: 预览

    private var previewSection: some View {
        Section {
            ZStack {
                PiPLayerView(pip: pip)
                    .frame(height: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                if !bus.connected {
                    Text("NO SIG")
                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }

            HStack {
                Text(statusText)
                    .font(.subheadline)
                    .foregroundColor(bus.connected ? .green : .orange)
                Spacer()
                Text(String(format: "%.1f s", bus.remaining))
                    .font(.system(size: 30, weight: .bold, design: .monospaced))
                    .foregroundColor(bus.remaining > 0 ? .red : .secondary)
            }
        } header: {
            Text("预览")
        }
    }

    private var statusText: String {
        if !bus.extensionPresent { return "扩展没装进来" }
        if !bus.connected { return "未开始采集" }
        return "采集已连接"
    }

    // MARK: 采集

    private var captureSection: some View {
        Section {
            HStack(spacing: 14) {
                BroadcastPicker()
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text("点左侧圆形按钮")
                        .font(.subheadline.weight(.medium))
                    Text("弹出面板后选「SubCD Broadcast」→ 点「开始直播」")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            HStack {
                Image(systemName: bus.connected
                      ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundColor(bus.connected ? .green : .orange)
                Text(bus.connected ? "已连上采集扩展" : (bus.extensionPresent
                      ? "还没开始采集" : "重签名时没勾选 PlugIns，或改了主 App 的 Bundle ID"))
                    .font(.caption)
                    .foregroundColor(bus.connected ? .secondary : .orange)
            }
        } header: {
            Text("1 · 启动屏幕采集")
        }
    }

    // MARK: 画中画

    private var pipSection: some View {
        Section {
            Button {
                pip.startPiP()
            } label: {
                Label("启动画中画", systemImage: "pip")
            }

            if let e = pip.lastError {
                Text(e).font(.caption).foregroundColor(.orange)
            }

            Text("画中画启动后直接切回游戏，倒计时会浮在游戏画面上。系统限制最多只有一个 PiP 窗口。")
                .font(.caption)
                .foregroundColor(.secondary)
        } header: {
            Text("2 · 悬浮倒计时")
        }
    }

    // MARK: 基础

    private var basicSection: some View {
        Section {
            sliderRow("替身 CD",
                      value: Binding(get: { config.cdSeconds },
                                     set: { config.cdSeconds = $0; save() }),
                      range: 8...30, step: 0.5, fmt: "%.1f s")

            Stepper("开表后静默：\(String(format: "%.1f", config.lockSeconds)) s",
                    value: Binding(get: { config.lockSeconds },
                                   set: { config.lockSeconds = $0; save() }),
                    in: 0.5...8.0, step: 0.5)

            Stepper("开局热身：\(String(format: "%.1f", config.warmupSeconds)) s",
                    value: Binding(get: { config.warmupSeconds },
                                   set: { config.warmupSeconds = $0; save() }),
                    in: 0.5...5.0, step: 0.5)

            Button("恢复默认") {
                config = CDConfig()
                save()
            }
            .foregroundColor(.red)
        } header: {
            Text("3 · 基础")
        } footer: {
            Text("静默期是防止一次替身被读成连续两次。热身期避开加载画面和回合横幅。")
        }
    }

    // MARK: 奥义点

    private var chakraSection: some View {
        Section {
            DisclosureGroup("奥义点", isExpanded: $showChakra) {

                Toggle("启用", isOn: Binding(
                    get: { config.useChakra },
                    set: { config.useChakra = $0; save() }))

                HStack {
                    Text("正在计时")
                    Spacer()
                    Text("\(pointsText(bus.metrics.chakra)) / \(config.chakraCount)")
                        .foregroundColor(bus.metrics.chakra >= 0 ? .green : .orange)
                        .font(.system(.body, design: .monospaced))
                }

                HStack {
                    Text("左 / 右")
                    Spacer()
                    Text("\(pointsText(bus.metrics.leftChakra)) / \(pointsText(bus.metrics.rightChakra))")
                        .foregroundColor(.secondary)
                        .font(.system(.body, design: .monospaced))
                }

                HStack {
                    Text("我在")
                    Spacer()
                    Text(bus.metrics.mySide >= 0
                         ? (bus.metrics.mySide == 0 ? "左" : "右")
                         : "待识别")
                        .foregroundColor(bus.metrics.mySide >= 0 ? .green : .secondary)
                }

                HStack {
                    Text("我的游戏昵称").font(.subheadline)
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
                    .foregroundColor(bus.metrics.mySide >= 0 ? .green : .secondary)

                Picker("我在哪一侧（决定计时哪边）", selection: Binding(
                    get: { config.chakraSide },
                    set: { config.chakraSide = $0; save() })) {
                    Text("我在左").tag(1)
                    Text("我在右").tag(0)
                }
                .pickerStyle(.segmented)

                Text(config.chakraSide == 0
                     ? "当前计时：左侧那位的奥义点"
                     : "当前计时：右侧那位的奥义点")
                    .font(.caption)
                    .foregroundColor(.orange)

                if !sideHintFromOCR.isEmpty {
                    Text(sideHintFromOCR)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                sliderRow("第一点 X",
                          value: Binding(get: { config.chakraX },
                                         set: { config.chakraX = $0; save() }),
                          range: 0...0.95, step: 0.0005, fmt: "%.4f")

                sliderRow("第一点 Y",
                          value: Binding(get: { config.chakraY },
                                         set: { config.chakraY = $0; save() }),
                          range: 0...0.95, step: 0.0005, fmt: "%.4f")

                sliderRow("点间距",
                          value: Binding(get: { config.chakraStepX },
                                         set: { config.chakraStepX = $0; save() }),
                          range: 0.002...0.06, step: 0.0005, fmt: "%.4f")

                sliderRow("右方第一点 X",
                          value: Binding(get: { config.chakraRightX },
                                         set: { config.chakraRightX = $0; save() }),
                          range: 0...0.95, step: 0.0005, fmt: "%.4f")

                sliderRow("亮度门槛",
                          value: Binding(get: { config.chakraLevel },
                                         set: { config.chakraLevel = $0; save() }),
                          range: 20...160, step: 5, fmt: "%.0f")

                Stepper("点数上限：\(config.chakraCount)",
                        value: Binding(get: { config.chakraCount },
                                       set: { config.chakraCount = $0; save() }),
                        in: 3...6)

                Button {
                    showPicker = true
                } label: {
                    Label("用截图取点（推荐）", systemImage: "target")
                }
                .foregroundColor(.blue)

                Button("重置点位到实测值") {
                    config.chakraX = 0.1605
                    config.chakraY = 0.1153
                    config.chakraStepX = 0.0130
                    config.chakraRightX = 0.8375
                    config.chakraCount = 4
                    save()
                }
                .foregroundColor(.blue)

                Picker("画面方向", selection: Binding(
                    get: { config.screenRotation },
                    set: { config.screenRotation = $0; save() })) {
                    Text("顺 90°").tag(90)
                    Text("逆 90°").tag(270)
                    Text("不旋转").tag(0)
                    Text("180°").tag(180)
                }
                .pickerStyle(.segmented)

                Text(config.screenRotation == 90
                     ? "采集缓冲是竖的，游戏画面在里面转了 90°。读数不对就换「逆 90°」试。"
                     : "读数不对就在四个方向里挨个试，对的那个两侧数字会和游戏里一致。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("4 · 奥义点通道")
        } footer: {
            Text("替身固定扣自己 1 点。对手那排比上一帧少 1 就开表，少 2 点以上（奥义）不认。")
        }
    }

    private func pointsText(_ v: Int) -> String {
        v >= 0 ? "\(v)" : "?"
    }

    private var sideHint: String {
        if bus.metrics.mySide >= 0 {
            let mine = bus.metrics.mySide == 0 ? "左" : "右"
            let opp = bus.metrics.mySide == 0 ? "右" : "左"
            return "已识别：你的昵称在\(mine)侧，正在计时\(opp)侧对手的点数"
        }
        if config.myNickname.trimmingCharacters(in: .whitespaces).isEmpty {
            return "填上昵称后自动判定你在哪一侧（血条旁会显示玩家名）"
        }
        return "等待识别昵称…进对局后每 3 秒试一次"
    }

    // MARK: 实时

    private var liveSection: some View {
        Section {
            row("对手点数", "\(pointsText(bus.metrics.chakra)) / \(config.chakraCount)",
                hot: bus.metrics.chakra >= 0)
            row("左 / 右", "\(pointsText(bus.metrics.leftChakra)) / \(pointsText(bus.metrics.rightChakra))",
                hot: false)
            row("我在", bus.metrics.mySide >= 0
                ? (bus.metrics.mySide == 0 ? "左" : "右") : "待识别",
                hot: bus.metrics.mySide >= 0)
            row("剩余", String(format: "%.2f s", bus.remaining), hot: bus.remaining > 0)
            row("上次触发", bus.metrics.reason.isEmpty ? "—" : "对手点数 -1", hot: true)
            row("采集画面", bus.metrics.bufW > 0
                ? "\(bus.metrics.bufW) × \(bus.metrics.bufH)" : "—", hot: false)
            // 生效点位。读数不对时先看这一行——它显示的是真正拿去算像素的
            // 归一化坐标，和截图里量出来的值一对就知道是配置旧了还是位置偏了。
            row("生效点位", String(format: "左%.4f 右%.4f 距%.4f ×%d",
                                config.chakraX, config.chakraRightX,
                                config.chakraStepX, config.chakraCount),
                hot: false)
        } header: {
            Text("5 · 实时")
        }
    }

    private func row(_ title: String, _ value: String, hot: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(hot ? .red : .secondary)
                .font(.system(.body, design: .monospaced))
        }
    }

    // MARK: 控件

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, step: Double,
                           fmt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: fmt, value.wrappedValue))
                    .foregroundColor(.secondary)
                    .font(.system(.body, design: .monospaced))
            }
            Slider(value: value, in: range, step: step)
        }
    }

    // MARK: 写入

    private func save() {
        SharedStore.saveConfig(config)
        ConfigRelay.current = config
    }
}
